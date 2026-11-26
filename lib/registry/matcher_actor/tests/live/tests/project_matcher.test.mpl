from ParserRuntime.Transform import default_context
from ParserRuntime.Value import (
  array_property,
  required,
  string_property
)
from ProjectMatcher import (
  PinnedMatcher,
  ProjectMatcher,
  pin,
  start,
  start_published,
  start_registry,
  read_status,
  stop
)
from PublishedMatcher import PublishedMatcher, ReleaseSelection, compile_bundle, compile_routes, select_parser
from Record import RawRecord, decode_segment_record
from RecordJson import parse_json_value
from RegistrySnapshot import BundleKey, read_at
from Resolve import RoutePlan, plan_route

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

fn compile_paused(key :: BundleKey, body :: String) -> PublishedMatcher!String do
  let bundle = compile_bundle(key, body)?
  if key.project_id == 1 && key.version == 5 do
    mark("compiling")?
    wait_signal("allow_compile")?
  end
  Ok(bundle)
end

fn body_at(loader :: PoolHandle, project :: Int, pin :: Int) -> (BundleKey, String)!String do
  let snapshot = read_at(loader, project, pin, None)?
  case snapshot.bundle do
    Published(key, body) -> Ok((key, body))
    _ -> Err("expected persisted publisher bundle")
  end
end

fn persisted_id(loader :: PoolHandle, project :: Int, pin :: Int, template :: String) -> Int!String do
  let (_, body) = body_at(loader, project, pin)?
  let parsers = array_property(required(parse_json_value(body)?, "storage")?, "parsers")?
  for parser in parsers do
    if string_property(parser, "template_id")? == template do
      return Option.ok_or(String.to_int(string_property(parser, "template_storage_id")?),
        "invalid persisted template storage ID")
    end
  end
  Err("persisted template is absent")
end

fn record(project :: Int, payload :: String) -> RawRecord!String do
  decode_segment_record("{\"project_id\":#{project},\"env\":\"prod\",\"service\":\"checkout\","
    <> "\"release\":\"r1\",\"ts\":100,\"observed_ts\":123,\"severity\":9,\"attrs\":{},"
    <> payload
    <> "}")
end

fn verify_routes(bundle :: PinnedMatcher,
  inputs :: List<RawRecord>,
  ids :: List<Option<Int>>) -> Int!String do
  for (i, input) in List.enumerate(inputs) do
    let id = case (i, plan_route(bundle.routes, bundle.routes.as_of_snapshot, input, default_context())) do
      (0, Ok(SdkTemplateHit(id))) -> id
      (1, Ok(ObjectShapeHit(id))) -> id
      (_, Ok(PrefixHit(id, _))) when i >= 2 -> id
      (_, Ok(MineUnknown)) -> 0
      _ -> return Err("record failed routing at #{bundle.routes.as_of_snapshot}")
    end
    let correct = case List.get(ids, i) do
      Some(expected) -> id == expected
      None -> id > 0
    end
    check(correct, "unexpected route ID at #{bundle.routes.as_of_snapshot}: #{id}")?
  end
  Ok(List.length(inputs))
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
  old_ids :: List<Option<Int>>
  new_ids :: List<Option<Int>>
  final_ids :: List<Option<Int>>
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

fn exercise(loader :: PoolHandle) -> Unit!String do
  let compiler = compile_paused
  let registry = start_registry()
  let matcher = start_published(registry, loader, 1, compiler)?
  let other = start(registry, loader, 2, compile_routes)?
  check(Result.is_err(start(registry, loader, 1, compile_routes)), "duplicate project watcher started")?
  let saved = read_saved_pin(loader)?
  check(saved == 4, "unit did not save the observed global pin")?
  let held = ready(matcher, saved, 3)?
  let other_bundle = ready(other, saved, 4)?
  check(Option.is_none(other_bundle.published), "route-only matcher supplied published parsers")?
  let sdk_id = persisted_id(loader, 1, saved, "tpl_Args")?
  let object_id = persisted_id(loader, 1, saved, "tpl_Object")?
  let other_id = persisted_id(loader, 2, saved, "tpl_Prefix")?
  let other_line = record(2, "\"body\":\"payment 17 done\"")?
  case plan_route(other_bundle.routes, saved, other_line, default_context()) do
    Ok(PrefixHit(id, _)) -> check(id == other_id, "project two prefix ID differed from storage")?
    _ -> return Err("project two failed to resolve its published prefix")
  end
  check(Result.is_err(plan_route(held.routes, saved, other_line, default_context())),
    "project one accepted a record from project two")?
  let empty = pin(matcher, 1)?
  check(empty.routes.as_of_snapshot == 1 && Option.is_none(empty.key) && Option.is_none(empty.published),
    "empty pin lost its identity")?
  let records = [
    record(1, "\"tpl\":{\"strings\":[\"order \",\" paid\"],\"args\":[17]}")?,
    record(1, "\"body\":{\"order\":{\"id\":17}}")?,
    record(1, "\"body\":\"payment 17 done\"")?,
    record(1, "\"body\":\"recovery complete\"")?
  ]
  let old_ids = [Some(sdk_id), Some(object_id), Some(0), Some(0)]
  let new_ids = [Some(sdk_id), Some(object_id), None, Some(0)]
  let _ = verify_routes(held, records, old_ids)?
  let jobs = for index in 0..4 do
    let reader = Reader {
      index: index,
      matcher: matcher,
      held: held,
      records: records,
      old_ids: old_ids,
      new_ids: new_ids,
      final_ids: [Some(sdk_id), Some(object_id), None, None]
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
  let prefix_id = persisted_id(loader, 1, 5, "tpl_Prefix")?
  check(prefix_id != other_id, "project-local prefix used the other project's identity")?
  let new_ids = [Some(sdk_id), Some(object_id), Some(prefix_id), Some(0)]
  let _ = verify_routes(fresh, records, new_ids)?
  mark("new")?
  let unchanged = ready(matcher, 6, 5)?
  let _ = verify_routes(unchanged, records, new_ids)?
  let publication = Option.ok_or(unchanged.published, "unchanged pin lost the compiled publication")?
  let protected = select_parser(publication, sdk_id, UnknownRelease)?
  check(publication.routes.as_of_snapshot == 5 && protected.has_protected_fields,
    "global pin advance changed the project publication or its PII metadata")?
  mark("unchanged")?
  wait_for(fn do
      case read_status(matcher) do
        Ok(view) ->
          case view.failure do
            Some(failure) -> failure.as_of_snapshot == Some(7)
              && String.contains(failure.reason, "unsupported registry storage version")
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
  let recovery_id = persisted_id(loader, 1, 8, "tpl_Recover")?
  let _ = verify_routes(recovered, records, [Some(sdk_id), Some(object_id), Some(prefix_id), Some(recovery_id)])?
  let current = Option.ok_or(recovered.published, "recovery lost the published parsers")?
  let latest = select_parser(current, recovery_id, UnknownRelease)?
  let earlier = select_parser(current, recovery_id, KnownReleaseVersion(1))?
  check(latest.version == 2 && earlier.version == 1
    && latest.valid_from_commit == Some("f3a2c1b"),
    "publication lost a live parser version or its release declaration")?
  let sdk_parser = select_parser(current, sdk_id, UnknownRelease)?
  check(List.head(sdk_parser.fields).pii == "secret"
    && !String.contains(sdk_parser.spec_source, "secret"),
    "publication PII overwrote the immutable SDK declaration")?
  check(Option.is_none((read_status(matcher)?).failure), "recovery preserved a stale failure")?
  let counts = for job in jobs do
    let outcome = Job.await(job)?
    let (batches, routed) = outcome?
    check(batches >= 3 && routed == batches * 8, "reader lost a batch or record")?
    routed
  end
  let _ = verify_routes(held, records, old_ids)?
  stop(matcher)?
  let restarted = start_published(registry, loader, 1, compiler)?
  let _ = ready(restarted, 8, 8)?
  check(Result.is_err(stop(matcher)), "stale matcher stopped its replacement")?
  check(Result.is_err(read_status(matcher)), "stale matcher acquired its replacement view")?
  let replay = pin(restarted, read_saved_pin(loader)?)?
  let key = Option.ok_or(replay.key, "replay missed the historical publication")?
  check(replay.routes.as_of_snapshot == saved && key.version == 3,
    "replay changed the unit pin or key")?
  let _ = verify_routes(replay, records, old_ids)?
  let historical = Option.ok_or(replay.published, "historical pin lost the published parsers")?
  let old_parser = select_parser(historical, sdk_id, UnknownRelease)?
  check(old_parser.spec_source == sdk_parser.spec_source && List.head(old_parser.fields).pii == "none",
    "historical replay read a later field classification")?
  let _ = ready(restarted, 8, 8)?
  stop(restarted)?
  stop(other)?
  let routed = List.reduce(counts, 0, fn(total, count) -> total + count end)
  println("Four Mesh reader actors routed all #{routed} records while compiling, refreshing, and recovering")
  Ok(())
end

fn run() -> Unit!String do
  let loader = Pool.open(Env.get("BIND_MATCHER_LOADER_URL", ""), 1, 4, 1000)?
  let result = exercise(loader)
  Pool.close(loader)
  result
end

test("project matcher publishes whole bundles while live readers retain their pins") do
  assert_eq(run(), Ok(()))
end
