from ParserCheck import PublishClickHouse
from ParserRuntime.Transform import default_context, ParserContext
from Publish import LandedPublishRequest, PublishTarget, publish_draft, publish_landed_draft
# Mesh 61f423a8 needs JsonValue here to lower the imported FieldValue layout.
from RecordJson import JsonValue
from RegistrySnapshot import read_at

fn publish_landed_fixture(pool :: PoolHandle, clickhouse :: PublishClickHouse, target :: PublishTarget,
  commit :: String, context :: ParserContext) -> Int!String do
  let site_id = U64.parse(Env.get("BIND_REGISTRY_TEST_SITE", "0"))?
  let skeleton_hash = U64.parse(Env.get("BIND_REGISTRY_TEST_HASH", "0"))?
  let request = LandedPublishRequest {
    commit_sha: commit,
    extractor_version: 2,
    path: Env.get("BIND_REGISTRY_TEST_PATH", ""),
    blob_sha: Env.get("BIND_REGISTRY_TEST_BLOB", ""),
    site_id: site_id,
    skeleton_hash: skeleton_hash,
    org_id: Env.get("BIND_REGISTRY_TEST_ORG", ""),
    repository_id: 901,
    service_id: "orders",
    deletion_epoch: Env.get_int("BIND_REGISTRY_TEST_EPOCH", 0),
    stage_id: Env.get_int("BIND_REGISTRY_TEST_STAGE", 0),
    repo: "github.com/fixture/repo"
  }
  publish_landed_draft(pool, clickhouse, target, request, context)
end

fn exercise() -> Int!String do
  let args = Env.args()
  if List.length(args) != 6 do
    return Err("expected draft path, project ID, template ID, event ID, and release commit")
  end
  let raw = File.read(List.get(args, 1))?
  let project = Option.ok_or(String.to_int(List.get(args, 2)), "invalid project ID")?
  let release = List.get(args, 5)
  let commit = if release == "" do
    None
  else
    Some(release)
  end
  let target = PublishTarget {
    project_id: project,
    template_id: List.get(args, 3),
    event_type_id: List.get(args, 4),
    origin: "agent",
    status: "active",
    release_commit: commit
  }
  let pool = Pool.open(Env.get("BIND_REGISTRY_TEST_PG", ""), 1, 1, 5000)?
  let clickhouse = PublishClickHouse {
    endpoint: Env.get("BIND_REGISTRY_TEST_CH", ""),
    user: "fixture_backfill",
    password: ""
  }
  let defaults = default_context()
  let fixtures = ParserContext {
    syslog_year: defaults.syslog_year,
    hash_keys: Some((Bytes.from_utf8("test-edge"), Bytes.from_utf8("test-server")))
  }
  let result = if Env.get("BIND_REGISTRY_TEST_LANDED", "") == "1" do
    publish_landed_fixture(pool, clickhouse, target, release, fixtures)
  else
    publish_draft(pool, clickhouse, target, raw, fixtures)
  end
  Pool.close(pool)
  result
end

fn read_bundle() -> String!String do
  let args = Env.args()
  let project = Option.ok_or(String.to_int(List.get(args, 2)), "invalid project ID")?
  let pin = Option.ok_or(String.to_int(List.get(args, 3)), "invalid snapshot pin")?
  let pool = Pool.open(Env.get("BIND_REGISTRY_TEST_LOADER_PG", ""), 1, 1, 5000)?
  let result = read_at(pool, project, pin, None)
  Pool.close(pool)
  let snapshot = result?
  case snapshot.bundle do
    Published(key, body) -> Ok("#{key.version}\n#{body}")
    _ -> Err("expected a published project bundle")
  end
end

fn main() do
  let args = Env.args()
  let result = if List.length(args) == 4 && List.get(args, 1) == "read" do
    read_bundle()
  else
    Result.map(exercise(), fn(snapshot) do "published #{snapshot}" end)
  end
  case result do
    Ok(output) -> println(output)
    Err(reason) ->
      println(reason)
      Process.exit(1)
  end
end
