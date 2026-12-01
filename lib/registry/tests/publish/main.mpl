from ParserCheck import PublishClickHouse
from ParserRuntime.Transform import default_context, ParserContext
from Publish import PublishTarget, publish_draft
# Mesh 61f423a8 needs JsonValue here to lower the imported FieldValue layout.
from RecordJson import JsonValue
from RegistrySnapshot import read_at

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
  let result = publish_draft(pool, clickhouse, target, raw, fixtures)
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
