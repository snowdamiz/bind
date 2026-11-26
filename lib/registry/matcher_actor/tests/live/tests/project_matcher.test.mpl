from HoleClasses import HoleClass
from Matcher import Step, add_template, empty_trie
from Parser import compile_spec
from ParserRuntime.Transform import default_context
from ParserRuntime.Value import (
  array_property,
  integer_token,
  property,
  required,
  string,
  string_property,
  strings
)
from ProjectMatcher import (
  PinnedMatcher,
  ProjectMatcher,
  pin,
  start,
  start_registry,
  read_status,
  stop
)
from Record import RawRecord, decode_segment_record
from RecordJson import JsonValue, parse_json_value
from RegistrySnapshot import BundleKey
from Resolve import RouteBundle, RoutePlan, SdkTemplate, plan_route
from RouteKeys import object_shape_signature, sdk_literal_hash

fn mark(name :: String) -> Unit!String do
  File.write(Env.get("BIND_MATCHER_SIGNALS", "") <> "/" <> name, "ready")
end

fn marked(name :: String) -> Bool do
  Result.is_ok(File.read(Env.get("BIND_MATCHER_SIGNALS", "") <> "/" <> name))
end

fn check(condition :: Bool, reason :: String) -> Unit!String do
  if condition do
    Ok(())
  else
    Err(reason)
  end
end

fn wait_for(predicate :: Fun() -> Bool, deadline :: Int, reason :: String) -> Unit!String do
  if predicate() do
    Ok(())
  else if Monotonic.now_nanos() >= deadline do
    Err(reason)
  else
    Timer.sleep(10)
    wait_for(predicate, deadline, reason)
  end
end

fn wait_signal(name :: String) -> Unit!String do
  wait_for(fn -> marked(name) end,
    Monotonic.now_nanos() + 10_000_000_000,
    "missing signal " <> name)
end

fn fixture_step(segment :: JsonValue) -> Step!String do
  case property(segment, "lit") do
    Some(value) -> Ok(Literal(string(value)?))
    None ->
      check(string_property(segment, "class")? == "int", "unsupported fixture hole")?
      Ok(Wildcard(HoleClass.Integer))
  end
end

# This deliberately supports only the three patterns exercised by this fixture.
fn index_spec(routes :: RouteBundle,
  raw :: JsonValue,
  authority :: JsonValue) -> RouteBundle!String do
  let spec = parse_json_value(string(raw)?)?
  let _ = compile_spec(spec)?
  let template_id = string_property(spec, "template")?
  let id = case property(authority, template_id) do
    Some(value) -> integer_token(value)?
    None -> return Err("fixture has no pinned storage ID for " <> template_id)
  end
  let pattern = required(spec, "match")?
  case string_property(pattern, "kind")? do
    "text" ->
      let steps = for segment in array_property(pattern, "segments")? do
        fixture_step(segment)?
      end
      Ok(%{routes | prefix: add_template(routes.prefix, id, steps)?})
    "object" ->
      let members = for path in strings(array_property(pattern, "shape")?)? do
        check(!String.contains(path, "."), "unsupported fixture object path")?
        (path, JsonNull)
      end
      let signature = object_shape_signature(members)
      Ok(%{routes | object_by_signature: Map.put(routes.object_by_signature, signature, id)})
    "args" ->
      let literals = strings(array_property(pattern, "strings")?)?
      let hash = sdk_literal_hash(literals)
      let candidate = SdkTemplate { template_id: id, strings: literals }
      Ok(%{routes | sdk_by_hash: Map.put(routes.sdk_by_hash, hash, [candidate])})
    _ -> Err("unsupported fixture pattern")
  end
end

fn compile_fixture(authorities :: JsonValue,
  key :: BundleKey,
  body :: String) -> RouteBundle!String do
  let authority = required(authorities, "#{key.project_id}/#{key.version}")?
  let specs = array_property(parse_json_value(body)?, "specs")?
  let routes = RouteBundle {
    project_id: key.project_id,
    as_of_snapshot: key.version,
    edge_by_service: Map.new(),
    sdk_by_hash: Map.new(),
    callsites_by_service: Map.new(),
    object_by_signature: Map.new(),
    prefix: empty_trie()
  }
  let compiled = List.reduce(specs,
    Ok(routes),
    fn(result, spec) -> index_spec(result?, spec, authority) end)?
  if key.project_id == 1 && key.version == 5 do
    mark("compiling")?
    wait_signal("allow_compile")?
  end
  Ok(compiled)
end

fn record(project :: Int, payload :: String) -> RawRecord!String do
  decode_segment_record("{\"project_id\":#{project},\"env\":\"prod\",\"service\":\"checkout\","
    <> "\"release\":\"r1\",\"ts\":100,\"observed_ts\":123,\"severity\":9,\"attrs\":{},"
    <> payload
    <> "}")
end

fn verify_routes(bundle :: PinnedMatcher,
  inputs :: List<RawRecord>,
  ids :: List<Int>) -> Int!String do
  let plans = for input in inputs do
    case plan_route(bundle.routes, bundle.routes.as_of_snapshot, input, default_context()) do
      Ok(SdkTemplateHit(id)) -> id
      Ok(ObjectShapeHit(id)) -> id
      Ok(PrefixHit(id, _)) -> id
      Ok(MineUnknown) -> 0
      _ -> return Err("record failed routing at #{bundle.routes.as_of_snapshot}")
    end
  end
  check(plans == ids, "unexpected route IDs at #{bundle.routes.as_of_snapshot}: #{plans}")?
  Ok(List.length(plans))
end

fn ready(matcher :: ProjectMatcher,
  global_pin :: Int,
  key_version :: Int) -> PinnedMatcher!String do
  wait_for(fn do
      case read_status(matcher) do
        Ok(view) ->
          case view.ready do
            Some(bundle) -> bundle.routes.as_of_snapshot == global_pin
            None -> false
          end
        Err(_) -> false
      end
    end,
    Monotonic.now_nanos() + 10_000_000_000,
    "project did not reach global pin #{global_pin}")?
  let bundle = pin(matcher, global_pin)?
  let key = Option.ok_or(bundle.key, "ready project had no bundle key")?
  check(key.project_id == bundle.routes.project_id && key.version == key_version,
    "global pin and project bundle key differed from expected values")?
  Ok(bundle)
end

struct Reader do
  index :: Int
  matcher :: ProjectMatcher
  held :: PinnedMatcher
  records :: List<RawRecord>
  old_ids :: List<Int>
  new_ids :: List<Int>
  final_ids :: List<Int>
end

fn read_batches(reader :: Reader,
  batches :: Int,
  records :: Int,
  deadline :: Int) -> (Int, Int)!String do
  check(Monotonic.now_nanos() < deadline, "reader did not observe the final pin")?
  let view = read_status(reader.matcher)?
  let latest = Option.ok_or(view.ready, "reader lost a valid matcher")?
  let global_pin = latest.routes.as_of_snapshot
  let expected = case global_pin do
    4 -> reader.old_ids
    5 -> reader.new_ids
    6 -> reader.new_ids
    8 -> reader.final_ids
    _ -> return Err("reader acquired unexpected global pin #{global_pin}")
  end
  let old_count = verify_routes(reader.held, reader.records, reader.old_ids)?
  let new_count = verify_routes(latest, reader.records, expected)?
  if batches == 0 do
    mark("reader_#{reader.index}_old")?
  end
  if global_pin == 4 && marked("compiling") && !marked("reader_#{reader.index}_during_compile") do
    mark("reader_#{reader.index}_during_compile")?
  end
  if global_pin >= 5 && !marked("reader_#{reader.index}_new") do
    mark("reader_#{reader.index}_new")?
  end
  if global_pin == 8 do
    Ok((batches + 1, records + old_count + new_count))
  else
    Timer.sleep(20)
    read_batches(reader, batches + 1, records + old_count + new_count, deadline)
  end
end

fn read_saved_pin(loader :: PoolHandle) -> Int!String do
  let rows = Pool.query(loader,
    "SELECT snapshot_version FROM public.loader_units WHERE shard_id = 1",
    [])?
  case rows do
    [row] -> Option.ok_or(String.to_int(Map.get(row, "snapshot_version")),
      "unreadable durable unit pin")
    _ -> Err("expected one durable loader unit")
  end
end

fn exercise(loader :: PoolHandle, authority :: JsonValue) -> Unit!String do
  let compiler = fn(key, body) -> compile_fixture(authority, key, body) end
  let registry = start_registry()
  let matcher = start(registry, loader, 1, compiler)?
  let other = start(registry, loader, 2, compiler)?
  check(Result.is_err(start(registry, loader, 1, compiler)), "duplicate project watcher started")?
  let saved = read_saved_pin(loader)?
  check(saved == 4, "unit did not save the observed global pin")?
  let held = ready(matcher, saved, 3)?
  let other_bundle = ready(other, saved, 4)?
  let storage = required(authority, "1/8")?
  let sdk_id = integer_token(required(storage, "tpl_Args")?)?
  let object_id = integer_token(required(storage, "tpl_Object")?)?
  let prefix_id = integer_token(required(storage, "tpl_Prefix")?)?
  let recovery_id = integer_token(required(storage, "tpl_Recover")?)?
  let other_id = integer_token(required(required(authority, "2/4")?, "tpl_Prefix")?)?
  let other_line = record(2, "\"body\":\"payment 17 done\"")?
  let _ = verify_routes(other_bundle, [other_line], [other_id])?
  check(Result.is_err(plan_route(held.routes, saved, other_line, default_context())),
    "project one accepted a record from project two")?
  let empty = pin(matcher, 1)?
  check(empty.routes.as_of_snapshot == 1 && Option.is_none(empty.key),
    "empty pin lost its identity")?
  let records = [
    record(1, "\"tpl\":{\"strings\":[\"order \",\" paid\"],\"args\":[17]}")?,
    record(1, "\"body\":{\"order_id\":17}")?,
    record(1, "\"body\":\"payment 17 done\"")?,
    record(1, "\"body\":\"recovery complete\"")?
  ]
  let old_ids = [sdk_id, object_id, 0, 0]
  let new_ids = [sdk_id, object_id, prefix_id, 0]
  let _ = verify_routes(held, records, old_ids)?
  let jobs = for index in 0..4 do
    let reader = Reader {
      index: index,
      matcher: matcher,
      held: held,
      records: records,
      old_ids: old_ids,
      new_ids: new_ids,
      final_ids: [sdk_id, object_id, prefix_id, recovery_id]
    }
    Job.async(fn do
      let result = read_batches(reader, 0, 0, Monotonic.now_nanos() + 35_000_000_000)
      case result do
        Err(reason) ->
          let _ = File.write(Env.get("BIND_MATCHER_SIGNALS", "") <> "/error_#{index}", reason)
          println("reader #{index} failed: #{reason}")
        Ok(_) -> ()
      end
      result
    end)
  end
  for index in 0..4 do
    wait_signal("reader_#{index}_old")?
  end
  mark("old")?
  for index in 0..4 do
    wait_signal("reader_#{index}_during_compile")?
  end
  mark("allow_compile")?
  for index in 0..4 do
    wait_signal("reader_#{index}_new")?
  end
  let fresh = ready(matcher, 5, 5)?
  let _ = verify_routes(fresh, records, new_ids)?
  mark("new")?
  let unchanged = ready(matcher, 6, 5)?
  let _ = verify_routes(unchanged, records, new_ids)?
  mark("unchanged")?
  wait_for(fn do
      case read_status(matcher) do
        Ok(view) ->
          case view.failure do
            Some(failure) -> failure.as_of_snapshot == Some(7)
              && String.contains(failure.reason, "fixture has no pinned storage ID for tpl_Recover")
            None -> false
          end
        Err(_) -> false
      end
    end,
    Monotonic.now_nanos() + 10_000_000_000,
    "failed compilation was not recorded")?
  let previous = ready(matcher, 6, 5)?
  let _ = verify_routes(previous, records, new_ids)?
  check(Result.is_err(pin(matcher, 7)), "failed global pin unexpectedly became selectable")?
  mark("failed")?
  let recovered = ready(matcher, 8, 8)?
  let _ = verify_routes(recovered, records, [sdk_id, object_id, prefix_id, recovery_id])?
  check(Option.is_none((read_status(matcher)?).failure), "recovery preserved a stale failure")?
  let counts = for job in jobs do
    let outcome = Job.await(job)?
    let (batches, routed) = outcome?
    check(batches >= 3 && routed == batches * 8, "reader lost a batch or record")?
    routed
  end
  let _ = verify_routes(held, records, old_ids)?
  stop(matcher)?
  let restarted = start(registry, loader, 1, compiler)?
  let _ = ready(restarted, 8, 8)?
  check(Result.is_err(stop(matcher)), "stale matcher stopped its replacement")?
  check(Result.is_err(read_status(matcher)), "stale matcher acquired its replacement view")?
  let replay = pin(restarted, read_saved_pin(loader)?)?
  let key = Option.ok_or(replay.key, "replay missed the historical publication")?
  check(replay.routes.as_of_snapshot == saved && key.version == 3,
    "replay changed the unit pin or key")?
  let _ = verify_routes(replay, records, old_ids)?
  let _ = ready(restarted, 8, 8)?
  stop(restarted)?
  stop(other)?
  let routed = List.reduce(counts, 0, fn(total, count) -> total + count end)
  println("Four Mesh reader actors routed all #{routed} records while compiling, refreshing, and recovering")
  Ok(())
end

fn run() -> Unit!String do
  let authority = parse_json_value(Env.get("BIND_MATCHER_AUTHORITY", ""))?
  let loader = Pool.open(Env.get("BIND_MATCHER_LOADER_URL", ""), 1, 4, 1000)?
  let result = exercise(loader, authority)
  Pool.close(loader)
  result
end

test("project matcher publishes whole bundles while live readers retain their pins") do
  assert_eq(run(), Ok(()))
end
