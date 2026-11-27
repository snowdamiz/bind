from EventVisibility import EventDeletionJournal, EventDeletions
from Logs import ClickHouseLogReader
from QueryExecution import (
  QueryBucket, QueryExecutor, QueryResult, QueryScope, ScopedQuery,
  execute, query_bucket, start_query_executor
)
from QueryRelation import QueryParameter, QueryWindow, RelationSource, compile_relation

fn check(condition :: Bool, message :: String) -> Unit!String do
  if condition do Ok(()) else Err(message) end
end

fn rejects(result :: QueryResult!String, message :: String) -> Unit!String do
  case result do
    Ok(_) -> Err("expected query rejection: #{message}")
    Err(error) -> check(String.contains(error, message), "expected #{message}, got #{error}")
  end
end

fn now_ms() -> Int = DateTime.to_unix_ms(DateTime.utc_now())

fn scope(project :: Int) -> QueryScope do
  QueryScope { project_id: project, registry_snapshot: 3, deletion_epoch: 0 }
end

fn statement(project :: Int, from_ns :: Int, until_ns :: Int, deletes :: List<U64>,
  filter :: String, bucket :: Option<QueryBucket>, label :: String) -> ScopedQuery!String do
  let journal = EventDeletionJournal { project_id: project, deletions: EventDeletions.ExcludeRecords(deletes) }
  let window = QueryWindow { from_ns: from_ns, until_ns: until_ns }
  let relation = compile_relation(project, window, RelationSource.LogRows, journal, [])?
  let scoped = String.replace(relation.sql, "project_id = #{project} AND",
    "project_id = toUInt32(getSetting('SQL_bind_project')) AND")
  let sql = """
SELECT 1 AS t513_#{label}, env, toString(getSetting('max_execution_time')) AS seconds,
  toString(getSetting('max_rows_to_read')) AS scan_cap,
  toString(getSetting('max_result_rows')) AS row_cap,
  toString(getSetting('max_memory_usage')) AS memory_cap
FROM (#{scoped})
WHERE service = {fixture_service:String}
ORDER BY env
"""
  let parameters = relation.parameters ++ [QueryParameter { name: "param_fixture_service", value: filter }]
  Ok(ScopedQuery { statement: %{relation | sql: sql, parameters: parameters},
    from_ns: from_ns, bucket: bucket })
end

fn data(result :: QueryResult, index :: Int) -> Json!String do
  let payload = Json.parse(result.body)?
  Json.array_get(Json.object_get(payload, "data")?, index)
end

fn expect(result :: QueryResult, labels :: List<String>, hit :: Bool, seconds :: String) -> Unit!String do
  check(result.cache_hit == hit && result.rows == List.length(labels),
    "expected hit=#{hit}, rows=#{List.length(labels)}; got hit=#{result.cache_hit}, rows=#{result.rows}")?
  for (index, label) in List.enumerate(labels) do
    let row = data(result, index)?
    check(Json.as_string(Json.object_get(row, "env")?)? == label, "unexpected label, wanted #{label}")?
    check(Json.as_string(Json.object_get(row, "seconds")?)? == seconds, "incorrect dashboard role")?
    check(Json.as_string(Json.object_get(row, "scan_cap")?)? == "500000000", "incorrect scan cap")?
    check(Json.as_string(Json.object_get(row, "row_cap")?)? == "10000", "incorrect row cap")?
    check(Json.as_string(Json.object_get(row, "memory_cap")?)? == "2147483648", "incorrect memory cap")?
  end
  Ok(())
end

fn cache_cases(executor :: QueryExecutor, hot_ns :: Int) -> Unit!String do
  let project = scope(101)
  let other = scope(202)
  let bucket = query_bucket(now_ms(), 86_400_000)?
  let finish = hot_ns + 1_000_000_000
  let original = statement(101, hot_ns, finish, [], "api", Some(bucket), "repeat")?
  let first = execute(executor, project, original)?
  expect(first, ["a-delete", "a-keep"], false, "5")?
  Timer.sleep(60)
  let repeat = execute(executor, project, original)?
  expect(repeat, ["a-delete", "a-keep"], true, "5")?
  check(repeat.queried_at_ms == first.queried_at_ms && repeat.age_ms >= first.age_ms + 50
    && repeat.expires_at_ms == Some(bucket.start_ms + bucket.width_ms),
    "cache hit must retain query time, advance age, and expire at the aligned boundary")?
  let reorder = %{original.statement | parameters: List.reverse(original.statement.parameters)}
  expect(execute(executor, project, %{original | statement: reorder})?, ["a-delete", "a-keep"], true, "5")?
  println("PASS repeat and reordered bindings hit the cache; age advanced #{repeat.age_ms - first.age_ms}ms")

  let filter = statement(101, hot_ns, finish, [], "worker", Some(bucket), "repeat")?
  expect(execute(executor, project, filter)?, ["a-alternate"], false, "5")?
  let other_query = statement(202, hot_ns, finish, [], "api", Some(bucket), "repeat")?
  check(other_query.statement.sql == original.statement.sql, "tenant proof requires identical SQL")?
  rejects(execute(executor, project, other_query), "authorized project")?
  expect(execute(executor, other, other_query)?, ["b-secret"], false, "5")?
  let next_registry = %{project | registry_snapshot: 4}
  expect(execute(executor, next_registry, original)?, ["a-delete", "a-keep"], false, "5")?
  let next_epoch = %{next_registry | deletion_epoch: 1}
  expect(execute(executor, next_epoch, original)?, ["a-delete", "a-keep"], false, "5")?
  # Change the epoch again with a compiled journal predicate against a row still on disk.
  let deleted = statement(101, hot_ns, finish, [U64.parse("1")?], "api", Some(bucket), "deleted")?
  let deleted_scope = %{next_epoch | deletion_epoch: 2}
  expect(execute(executor, deleted_scope, deleted)?, ["a-keep"], false, "5")?
  expect(execute(executor, deleted_scope, deleted)?, ["a-keep"], true, "5")?
  expect(execute(executor, other, other_query)?, ["b-secret"], true, "5")?
  println("PASS filters, authorized project, registry version, and epoch separated real results")
  Ok(())
end

fn boundary_bucket() -> QueryBucket!String do
  let now = now_ms()
  let bucket = query_bucket(now, 2_000)?
  if now - bucket.start_ms > 500 do
    Timer.sleep(bucket.start_ms + bucket.width_ms - now + 5)
    boundary_bucket()
  else
    Ok(bucket)
  end
end

fn boundary_case(executor :: QueryExecutor, hot_ns :: Int) -> Unit!String do
  let bucket = boundary_bucket()?
  let expires = bucket.start_ms + bucket.width_ms
  let current = statement(101, hot_ns, hot_ns + 1_000_000_000, [], "api", Some(bucket), "boundary")?
  let first = execute(executor, scope(101), current)?
  check(!first.cache_hit && first.expires_at_ms == Some(expires), "initial boundary metadata")?
  check(execute(executor, scope(101), current)?.cache_hit, "expected hit before bucket close")?
  let remaining = expires - now_ms()
  if remaining >= 0 do
    Timer.sleep(remaining + 5)
  end
  rejects(execute(executor, scope(101), current), "current cache bucket")?
  let next = query_bucket(now_ms(), bucket.width_ms)?
  check(!execute(executor, scope(101), %{current | bucket: Some(next)})?.cache_hit, "expected miss after bucket close")?
  println("PASS same statement hit before the bucket closed and missed in the next bucket")
  Ok(())
end

fn budget_cases(executor :: QueryExecutor, hot_ns :: Int, cold_ns :: Int) -> Unit!String do
  let oldest = statement(101, cold_ns, cold_ns + 1_000_000_000, [], "api", None, "cold")?
  let result = execute(executor, scope(101), oldest)?
  expect(result, ["a-cold"], false, "15")?
  check(result.expires_at_ms == None, "uncached read has no expiry")?
  let current = statement(101, hot_ns, hot_ns + 1_000_000_000, [], "api", None, "rejected")?
  let original = current.statement
  let override = QueryParameter { name: "SQL_bind_project", value: "202" }
  let invalid = %{original | parameters: [override] ++ original.parameters}
  rejects(execute(executor, scope(101), %{current | statement: invalid}), "binding names")?
  let duplicate = %{original | parameters: original.parameters ++ original.parameters}
  rejects(execute(executor, scope(101), %{current | statement: duplicate}), "binding names")?
  let long_value = String.join(List.map(Range.to_list(0..2001), fn _ -> "&" end), "")
  let large = QueryParameter { name: "param_long_value", value: long_value }
  let oversize = %{original | parameters: [large]}
  rejects(execute(executor, scope(101), %{current | statement: oversize}), "HTTP parameter budget")?

  let bucket = query_bucket(now_ms(), 86_400_000)?
  let failure = %{original | sql: "SELECT no_such_column AS t513_failed FROM (#{original.sql})"}
  let failing_query = %{current | statement: failure, bucket: Some(bucket)}
  rejects(execute(executor, scope(101), failing_query), "ClickHouse query failed")?
  rejects(execute(executor, scope(101), failing_query), "ClickHouse query failed")?
  let too_many = %{original | sql: """
SELECT arrayJoin(range(10001)) AS t513_rowcap FROM (#{original.sql}) LIMIT 10001
"""}
  rejects(execute(executor, scope(101), %{current | statement: too_many}), "ClickHouse query failed")?
  println("PASS dashboard profiles, encoded request budgets, 10001-row rejection, and failed reads")
  Ok(())
end

fn wait_for_holds(signal :: String, deadline_ns :: Int) -> Unit!String do
  if Result.is_ok(File.read(signal)) do
    return Ok(())
  end
  if Monotonic.now_nanos() >= deadline_ns do
    return Err("six queries did not reach the transport")
  end
  Timer.sleep(10)
  wait_for_holds(signal, deadline_ns)
end

fn concurrency_case(hot_ns :: Int) -> Unit!String do
  let hot = ClickHouseLogReader { endpoint: Env.get("FIXTURE_HOLD_ENDPOINT", ""),
    user: "fixture_dash", password: "" }
  let executor = start_query_executor(hot, Some(%{hot | user: "fixture_dash_long"}))?
  let project = scope(101)
  let other = scope(202)
  let request = statement(101, hot_ns, hot_ns + 1_000_000_000, [], "api", None, "hold")?
  let jobs = for _ in 0..6 do
    Job.async(fn -> execute(executor, project, request) end)
  end
  check(List.length(jobs) == 6, "fixture must spawn six reads")?
  wait_for_holds(Env.get("FIXTURE_HOLD_READY", ""), Monotonic.now_nanos() + 3_000_000_000)?
  rejects(execute(executor, project, request), "query concurrency limit")?
  let other_request = statement(202, hot_ns, hot_ns + 1_000_000_000, [], "api", None, "hold")?
  let isolated = execute(executor, other, other_request)?
  check(isolated.rows == 0, "other project should execute while project 101 is capped")?
  for job in jobs do
    let completion = Job.await_timeout(job, 2_000)?
    let received = completion?
    check(received.rows == 0, "held query did not complete")?
  end
  let resumed = execute(executor, project, request)?
  check(resumed.rows == 0, "completed queries must release their slots")?
  println("PASS six in-flight reads capped their project, another project ran, and admission recovered")
  let bucket = query_bucket(now_ms(), 86_400_000)?
  let slow = statement(101, hot_ns, hot_ns + 1_000_000_000, [], "api", Some(bucket), "deadline")?
  let started = Monotonic.now_nanos()
  check(Result.is_err(execute(executor, project, slow)), "held dashboard read must time out")?
  let elapsed = (Monotonic.now_nanos() - started) / 1_000_000
  check(elapsed >= 4_500 && elapsed < 6_500, "hot request deadline outside expected window: #{elapsed}ms")?
  check(!execute(executor, project, slow)?.cache_hit, "timed-out read must not be cached")?
  check(execute(executor, project, slow)?.cache_hit, "successful retry should cache")?
  println("PASS held dashboard read timed out in #{elapsed}ms; successful retry populated cache")
  Ok(())
end

fn main_result() -> Unit!String do
  let hot_ns = Env.get_int("FIXTURE_HOT_NS", 0)
  if Env.get("FIXTURE_HOLD_ENDPOINT", "") != "" do
    return concurrency_case(hot_ns)
  end
  let endpoint = Env.get("FIXTURE_CLICKHOUSE", "")
  let hot = ClickHouseLogReader { endpoint: endpoint, user: "fixture_dash", password: "" }
  let cold = %{hot | user: "fixture_dash_long"}
  let executor = start_query_executor(hot, Some(cold))?
  let cold_ns = Env.get_int("FIXTURE_COLD_NS", 0)
  cache_cases(executor, hot_ns)?
  boundary_case(executor, hot_ns)?
  budget_cases(executor, hot_ns, cold_ns)?
  Ok(())
end

fn main() do
  case main_result() do
    Ok(_) -> ()
    Err(error) ->
      println(error)
      Process.exit(1)
  end
end
