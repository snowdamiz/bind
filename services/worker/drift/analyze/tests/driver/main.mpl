from DriftAnalyze import (
  AuthorizedDriftPull,
  DriftAnalyzeOutcome,
  DriftForkPolicy,
  run_drift_analysis
)
from DriftImpact import DriftBaseSitePin, DriftRegistryProjection
from DriftPinnedIndex import DriftExtractedFile, DriftEvidenceStop, DriftFilePin, DriftFileRevision
from DriftReports import DriftReportPublication
from DriftServiceScope import DriftServiceRequest
from GithubAttempt import GithubAttempt, GithubOutcome
from GithubBudgetPolicy import GithubWork, system_github_clock
from IncrementalCheckout import RepositoryScope

fn get(path :: String, limit :: Int) -> HttpResponse!String do
  let origin = Env.get("DRIFT_FIXTURE_ORIGIN", "")
  if !Regex.is_match(~r/\Ahttp:\/\/127\.0\.0\.1:[1-9][0-9]{0,4}\z/, origin) do
    return Err("expected loopback origin")
  end
  Http.build(:get, origin <> path)
    |> Http.max_response_bytes(limit)
    |> Http.max_redirects(0)
    |> Http.timeout(5000)
    |> Http.send()
end

fn pull_get(repo :: RepositoryScope, target :: String, limit :: Int) -> HttpResponse!String do
  if repo.installation_id != 701 || repo.repository_id != 901 do
    return Err("wrong fixture origin grant")
  end
  get("/repositories/#{repo.repository_id}#{target}", limit)
end

fn source_index(pin :: DriftFilePin) -> GithubOutcome<Option<DriftExtractedFile>>!String do
  let (side, source_id) = case pin.revision do
    MergeBaseFile -> ("base", pin.origin_repo_id)
    OriginHeadFile -> ("head", pin.origin_repo_id)
    ForkHeadFile(id) -> ("fork", id)
  end
  let reply = get("/fixture/source/#{pin.installation_id}/#{pin.origin_repo_id}/#{side}/#{source_id}/#{pin.commit_sha}/#{pin.project_id}/#{pin.deletion_epoch}/#{pin.extractor_version}/#{pin.path}",
    1048576)?
  case reply.status do
    404 -> Ok(GithubComplete(None))
    429 -> Ok(GithubReschedule(1800000005000))
    200 ->
      let parsed = Json.parse(reply.body)?
      let sha = Json.as_string(Json.object_get(parsed, "commit")?)?
      let blob = Json.as_string(Json.object_get(parsed, "blob")?)?
      let sites = Json.encode(Json.object_get(parsed, "sites")?)
      Ok(GithubComplete(Some(DriftExtractedFile {
        pin: %{pin | commit_sha: sha},
        blob_sha: blob,
        callsites_json: sites
      })))
    _ -> Err("unexpected fixture source response")
  end
end

# Fixture-only exact projection with an independently recorded template-site
# link and a single declared parser hole binding. Production supplies its own.
fn resolve_registry(pool :: PoolHandle,
  pin :: DriftBaseSitePin) -> Option<DriftRegistryProjection>!String do
  let file = pin.file
  if pin.service_id != "checkout" || file.revision != MergeBaseFile do
    return Err("unexpected fixture registry scope")
  end
  let rows = Repo.transaction(pool,
    fn(conn :: borrow PgConn) do
      let _ = Pg.execute(conn, "SET TRANSACTION ISOLATION LEVEL READ COMMITTED, READ ONLY", [])?
      let _ = Pg.execute(conn, "SET LOCAL statement_timeout = '1500ms'", [])?
      let _ = Pg.query(conn,
        "SELECT set_config('bind.org_id', $1, true), set_config('bind.project_id', $2, true)",
        [file.org_id, "#{file.project_id}"])?
      Pg.query(conn,
        """
      SELECT template.storage_id, template.event_type_id, spec.spec #>> '{fields,0,id}' AS field_id
      FROM public.repo_snapshots snapshot
      JOIN public.repo_file_indexes file
        ON (file.project_id, file.repo_id) = (snapshot.project_id, snapshot.repo_id)
        AND file.id = ANY (snapshot.file_index_ids)
      JOIN public.chat_code_template_sites fact
        ON (fact.project_id, fact.repo_id, fact.file_index_id) = (file.project_id, file.repo_id, file.id)
      JOIN public.registry_templates template
        ON (template.project_id, template.id) = (fact.project_id, fact.template_id)
      JOIN public.registry_parser_specs spec
        ON (spec.project_id, spec.template_id, spec.version) = (template.project_id, template.id, 1)
      CROSS JOIN public.deletion_read_snapshot($1::bigint) authority
      WHERE (snapshot.project_id, snapshot.repo_id, snapshot.commit_sha, snapshot.extractor_version) =
          ($1::bigint, $2::bigint, $3::public.repo_git_sha, $4::integer)
        AND file.path = $5 AND file.blob_sha = $6 AND fact.site_id = $7::public.callsite_uint64
        AND authority.epoch = $8::bigint AND authority.decision = 'exclude_records'
        AND spec.valid_from_commit = snapshot.commit_sha
        AND spec.spec #>> '{fields,0,from,hole}' = 'amount'
      """,
        [
          "#{file.project_id}",
          "#{file.origin_repo_id}",
          file.commit_sha,
          "#{file.extractor_version}",
          file.path,
          pin.blob_sha,
          U64.to_string(pin.site_id),
          "#{file.deletion_epoch}"
        ])
    end)?
  case rows do
    [] -> Ok(None)
    [row] ->
      let template = U64.parse(Map.get(row, "storage_id"))?
      let fields = case Env.get("DRIFT_FIXTURE_REGISTRY", "") do
        "partial" -> Map.new()
        "bad-field" -> Map.from_list([(0, "fld_Unregistered")])
        _ -> Map.from_list([(0, Map.get(row, "field_id"))])
      end
      Ok(Some(DriftRegistryProjection {
        site: pin,
        template_id: template,
        event_type_id: Map.get(row, "event_type_id"),
        fields_by_hole: fields,
        last_template: None,
        protected_event: None
      }))
    _ -> Err("ambiguous fixture projection")
  end
end

fn describe(outcome :: DriftAnalyzeOutcome) -> String do
  case outcome do
    DriftAnalyzePublication(Published(receipt)) -> "published #{receipt.report_id} #{receipt.deletion_epoch}"
    DriftAnalyzePublication(AlreadyPublished(receipt)) -> "replayed #{receipt.report_id} #{receipt.deletion_epoch}"
    DriftAnalyzePublication(AuthorityChanged) -> "publication authority changed"
    DriftAnalyzePublication(Superseded) -> "admission superseded"
    DriftAnalyzePublication(PullChanged) -> "publication pull changed"
    DriftAnalyzeClosed -> "closed"
    DriftAnalyzeSuperseded -> "head changed"
    DriftAnalyzeChanged -> "pull changed"
    DriftAnalyzeForkIgnored -> "fork ignored"
    DriftAnalyzeUnavailable(DriftPinnedFileUnavailable(_)) -> "source unavailable"
    DriftAnalyzeUnavailable(DriftAuthorityUnavailable) -> "authority unavailable"
    DriftAnalyzeUnavailable(DriftMergeBaseUnavailable) -> "merge base unavailable"
    DriftAnalyzeUnavailable(DriftHeadRepositoryUnavailable) -> "head repository unavailable"
    DriftAnalyzeUnavailable(DriftPinnedFileTooLarge(_)) -> "index too large"
    DriftAnalyzeUnavailable(_) -> "unexpected unavailable result"
    DriftAnalyzeReschedule(at) -> "reschedule #{at}"
  end
end

fn run() -> Unit!String do
  let repo = RepositoryScope { installation_id: 701, repository_id: 901 }
  let scope = DriftServiceRequest {
    org_id: Env.get("DRIFT_FIXTURE_ORG", ""),
    project_id: 71,
    repository: repo
  }
  let number = Option.ok_or(String.to_int(Env.get("DRIFT_FIXTURE_PULL", "")),
    "invalid fixture pull number")?
  let policy = if Env.get("DRIFT_FIXTURE_FORKS", "") == "ignore" do
    IgnoreForks
  else
    AnalyzeForks
  end
  let request = AuthorizedDriftPull {
    scope: scope,
    pull_number: number,
    expected_head: None,
    extractor_version: 2,
    forks: policy
  }
  let attempt = GithubAttempt {
    installation: repo.installation_id,
    work: Background,
    failed_attempts: 0,
    clock: system_github_clock()
  }
  let db = Env.get("DRIFT_FIXTURE_DB", "")
  if !Regex.is_match(~r/\Apostgresql:\/\/bind_worker@127\.0\.0\.1:[0-9]+\/bind_test\?sslmode=disable\z/,
    db) do
    return Err("expected disposable worker database")
  end
  let pool = Pool.open(db, 1, 1, 5000)?
  let result = run_drift_analysis(pool,
    db,
    attempt,
    request,
    pull_get,
    source_index,
    fn pin -> if Env.get("DRIFT_FIXTURE_REGISTRY", "") == "unknown" do
      Ok(None)
    else
      resolve_registry(pool, pin)
    end end)
  Pool.close(pool)
  println(describe(result?))
  Ok(())
end

fn main() do
  case run() do
    Ok(_) -> ()
    Err(reason) -> panic(reason)
  end
end
