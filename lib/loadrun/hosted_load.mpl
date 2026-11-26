from EventProjection import project_hosted_defaults
from LoadPlan import Projection, SelectedUnit, selected_projects
from ParserRuntime.Transform import ParserContext
from ProjectMatcher import MatcherRegistry, PinnedMatcher, ProjectMatcher, pin, start_published, start_registry, stop
from PublishedMatcher import ReleaseSelection, compile_bundle, select_parser
from RawLog import project_raw_log
from Record import RawRecord
from RecordJson import JsonValue, parse_json_value
from Resolve import plan_route

struct MatcherState do
  registry :: MatcherRegistry
  pool :: PoolHandle
  workers :: Map<Int, ProjectMatcher>
end

service MatcherCache do
  fn init(registry :: MatcherRegistry, pool :: PoolHandle) -> MatcherState do
    MatcherState { registry: registry, pool: pool, workers: Map.new() }
  end

  call GetWorker(project :: Int) :: ProjectMatcher!String do |state|
    if Map.has_key(state.workers, project) do
      (state, Ok(Map.get(state.workers, project)))
    else
      case start_published(state.registry, state.pool, project, compile_bundle) do
        Ok(worker) -> (%{state | workers: Map.put(state.workers, project, worker)}, Ok(worker))
        Err(reason) -> (state, Err(reason))
      end
    end
  end

  call Workers() :: List<ProjectMatcher> do |state|
    (state, Map.values(state.workers))
  end
end

pub struct HostedMatchers do
  pool :: PoolHandle
  cache :: Pid
end

pub fn start_hosted_matchers(database_url :: String) -> HostedMatchers!String do
  let pool = Pool.open(database_url, 0, 4, 1000)?
  Ok(HostedMatchers { pool: pool, cache: MatcherCache.start(start_registry(), pool) })
end

pub fn stop_hosted_matchers(matchers :: HostedMatchers) do
  for matcher in MatcherCache.workers(matchers.cache) do
    case stop(matcher) do
      Ok(_) -> ()
      Err(reason) -> io_eprintln("loader: matcher shutdown: #{reason}")
    end
  end
  Pool.close(matchers.pool)
end

struct ProjectPolicy do
  default_field_policy :: Bool
  no_repo :: Bool
  releases :: Map<(String, String), Map<String, Int>>
end

pub struct HostedUnit do
  policies :: Map<Int, ProjectPolicy>
  bundles :: Map<Int, PinnedMatcher>
end

fn read_versions(entries :: List<(String, JsonValue)>) -> Map<String, Int>!String do
  let versions = for (template, value) in entries do
    case value do
      JsonNumber(number) ->
        let version = Option.ok_or(String.to_int(number), "invalid hosted release parser version")?
        if version < 1 || version > 4294967295 do
          return Err("invalid hosted release parser version")
        end
        (template, version)
      _ -> return Err("invalid hosted release parser version")
    end
  end
  Ok(Map.from_list(versions))
end

fn read_policy(value :: JsonValue) -> ProjectPolicy!String do
  case value do
    JsonObject(entries) ->
      let fields = Map.from_list(entries)
      if !Map.has_key(fields, "default_field_policy") || !Map.has_key(fields, "no_repo")
        || !Map.has_key(fields, "releases") do
        return Err("invalid hosted project authority")
      end
      case (Map.get(fields, "default_field_policy"), Map.get(fields, "no_repo"), Map.get(fields, "releases")) do
        (JsonBool(defaults), JsonBool(no_repo), JsonArray(releases)) ->
          let versions = for release in releases do
            case release do
              JsonArray([JsonString(service_name), JsonString(name), JsonObject(templates)]) ->
                ((service_name, name), read_versions(templates)?)
              _ -> return Err("invalid hosted release authority")
            end
          end
          Ok(ProjectPolicy { default_field_policy: defaults, no_repo: no_repo, releases: Map.from_list(versions) })
        _ -> Err("invalid hosted project authority")
      end
    _ -> Err("invalid hosted project authority")
  end
end

pub fn pin_hosted_unit(matchers :: HostedMatchers,
  selected :: SelectedUnit,
  deleted :: Set<Int>,
  authority :: String) -> HostedUnit!String do
  let entries = case parse_json_value(authority)? do
    JsonObject(policies) -> policies
    _ -> return Err("invalid hosted unit authority")
  end
  let policies = for (key, value) in entries do
    (Option.ok_or(String.to_int(key), "invalid hosted project ID")?, read_policy(value)?)
  end
  let projects = List.filter(Set.to_list(selected_projects(selected)), fn project -> !Set.contains(deleted, project) end)
  let bundles = for project in projects do
    let matcher = MatcherCache.get_worker(matchers.cache, project)?
    (project, pin(matcher, selected.pin.snapshot_version)?)
  end
  Ok(HostedUnit { policies: Map.from_list(policies), bundles: Map.from_list(bundles) })
end

fn release_for(policy :: ProjectPolicy,
  record :: RawRecord,
  template :: String) -> ReleaseSelection do
  let key = (record.service_name, record.release)
  if Map.has_key(policy.releases, key) do
    let versions = Map.get(policy.releases, key)
    if Map.has_key(versions, template) do
      KnownReleaseVersion(Map.get(versions, template))
    else
      UnresolvedRelease
    end
  else if policy.no_repo do
    UnknownRelease
  else
    UnresolvedRelease
  end
end

pub fn project_hosted_record(unit :: HostedUnit, global_pin :: Int, record :: RawRecord) -> Projection!String do
  if Option.is_some(record.edge) do
    return Err("edge record requires separate projection authority")
  end
  let project = record.project_id
  if !Map.has_key(unit.policies, project) do
    return Err("hosted projection is missing project policy authority")
  end
  let policy = Map.get(unit.policies, project)
  if !policy.default_field_policy do
    return Err("hosted projection requires default field policy authority")
  end
  if !Map.has_key(unit.bundles, project) do
    return Err("hosted projection is missing the pinned project matcher")
  end
  let bundle = Map.get(unit.bundles, project)
  let observed = DateTime.from_unix_secs(record.observed_ts / 1000000000)?
  let year = String.slice(DateTime.to_iso8601(observed), 0, 4)
  let context = ParserContext {
    syslog_year: Option.ok_or(String.to_int(year), "invalid observed year")?,
    hash_keys: None
  }
  let route = case plan_route(bundle.routes, global_pin, record, context) do
    Ok(route) -> route
    Err(_) -> return Err("could not resolve a pinned hosted route")
  end
  let template_id = case route do
    SdkTemplateHit(id) -> id
    ObjectShapeHit(id) when Option.is_none(record.callsite) -> id
    PrefixHit(id, _) when Option.is_none(record.callsite) -> id
    _ when Option.is_some(record.callsite) -> return Err("call-site record requires pinned call-site authority")
    RegisterSdkTemplate(_, _) | MineUnknown ->
      case release_for(policy, record, "") do
        UnknownRelease -> return project_raw_log(record)
        _ -> return Err("unmatched record requires pinned release authority")
      end
    _ -> return Err("record requires separate projection authority")
  end
  let publication = Option.ok_or(bundle.published, "hosted route requires a published matcher")?
  if !Map.has_key(publication.templates, template_id) do
    return Err("hosted route has no published template")
  end
  let template = Map.get(publication.templates, template_id)
  let parser = select_parser(publication, template_id, release_for(policy, record, template.template_id))?
  case project_hosted_defaults(bundle, global_pin, template_id, parser.version, record, context)? do
    HostedMatch(projection) -> Ok(projection)
    HostedMiss -> Err("published parser missed the resolved hosted route")
    RequiresStage3 -> Err("hosted route requires stage 3 before either row can be prepared")
  end
end
