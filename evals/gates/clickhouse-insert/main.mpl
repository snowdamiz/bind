fn fail(message :: String) do
  println("FAIL ClickHouse insert gate. #{message}")
  Process.exit(1)
end

fn request(url :: String) do
  Http.build(:post, url)
    |> Http.header("X-ClickHouse-User", "bind_gate")
    |> Http.header("X-ClickHouse-Key", Env.get("BIND_GATE_PASSWORD", ""))
    |> Http.query("wait_end_of_query", "1")
    |> Http.timeout(30_000)
    |> Http.max_redirects(0)
    |> Http.max_response_bytes(65_536)
end

fn expect_body(phase :: String, handle, expected :: String) do
  case Http.send(handle) do
    Err(error) -> fail("#{phase} HTTP request failed. #{error}")
    Ok(response) ->
      if response.status != 200 do
        fail("#{phase} returned HTTP #{response.status}. #{response.body}")
      end
      if response.body != expected do
        fail("#{phase} expected body [#{expected}], received [#{response.body}]")
      end
      println("#{phase} HTTP 200 #{String.trim(response.body)}")
  end
end

fn sql(url :: String, phase :: String, statement :: String, expected :: String) do
  expect_body(phase,
    request(url)
      |> Http.body(statement),
    expected)
end

fn block(first :: Int) -> String do
  let rows = List.map(Range.to_list(first..(first + 100000)), fn rec_seq -> "#{rec_seq}\n" end)
  String.join(rows, "")
end

fn insert(url :: String, phase :: String, token :: String, rows :: String) do
  let handle = request(url)
    |> Http.query("query_id", phase)
    |> Http.query("query", "INSERT INTO insert_gate (rec_seq) FORMAT TabSeparated")
    |> Http.query("async_insert", "0")
    |> Http.query("insert_deduplicate", "1")
    |> Http.query("insert_deduplication_token", token)
    |> Http.query("input_format_parallel_parsing", "0")
    |> Http.query("max_insert_block_size", "100000")
    |> Http.query("min_insert_block_size_rows", "100000")
    |> Http.body(rows)
  expect_body(phase, handle, "")
end

fn counts(url :: String, phase :: String, a :: Int, b :: Int, distinct :: Int) do
  sql(url,
    phase,
    "SELECT count(), countIf(rec_seq BETWEEN 1 AND 100000), countIf(rec_seq BETWEEN 100001 AND 200000), uniqExact(rec_seq) FROM insert_gate FORMAT TabSeparated",
    "#{a + b}\t#{a}\t#{b}\t#{distinct}\n")
end

fn main() do
  let url = Env.get("BIND_GATE_HTTP_URL", "")
  if url == "" || Env.get("BIND_GATE_PASSWORD", "") == "" do
    fail("Run evals/gates/clickhouse-insert/run.sh to start the local server.")
  end
  sql(url, "version", "SELECT version() FORMAT TabSeparated", "26.3.72.6\n")
  sql(url,
    "create",
    "CREATE TABLE insert_gate (rec_seq UInt64) ENGINE = ReplicatedMergeTree('/bind-gate/insert_gate', 'local') ORDER BY rec_seq SETTINGS replicated_deduplication_window = 100, replicated_deduplication_window_seconds = 691200",
    "")
  println("Counts are total, block A range, block B range, and distinct rec_seq.")
  counts(url, "initial counts", 0, 0, 0)
  let a = block(1)
  let b = block(100001)
  insert(url, "insert-a", "unit-1-chunk-0-insert_gate", a)
  counts(url, "after A", 100000, 0, 100000)
  insert(url, "insert-b", "unit-1-chunk-1-insert_gate", b)
  counts(url, "after B", 100000, 100000, 200000)
  insert(url, "replay-a", "unit-1-chunk-0-insert_gate", a)
  counts(url, "after replay A", 100000, 100000, 200000)
  insert(url, "replay-b", "unit-1-chunk-1-insert_gate", b)
  counts(url, "after replay B", 100000, 100000, 200000)
  insert(url, "insert-a-new-token", "unit-2-chunk-0-insert_gate", a)
  counts(url, "after A with a fresh token", 200000, 100000, 200000)
  sql(url, "flush part log", "SYSTEM FLUSH LOGS part_log", "")
  let expected_parts = String.join([
      "insert-a\t100000\tcommitted\n",
      "insert-a-new-token\t100000\tcommitted\n",
      "insert-b\t100000\tcommitted\n",
      "replay-a\t100000\tINSERT_WAS_DEDUPLICATED\n",
      "replay-b\t100000\tINSERT_WAS_DEDUPLICATED\n"
    ],
    "")
  sql(url,
    "part log (query ID, rows, outcome)",
    "SELECT query_id, rows, if(error = 0, 'committed', errorCodeToName(error)) FROM system.part_log WHERE database = 'default' AND table = 'insert_gate' AND event_type = 'NewPart' ORDER BY query_id FORMAT TabSeparated",
    expected_parts)
  println("PASS ClickHouse insert assertions")
end
