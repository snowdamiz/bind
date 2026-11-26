from EventVisibility import EventDeletionJournal, EventDeletions, read_event_visibility
from Events import ClickHouseEventReader, EventCountQuery, count_visible_events

fn require<T>(result :: T!String) -> T do
  case result do
    Ok(value) -> value
    Err(error) ->
      panic(error)
      require(result)
  end
end

fn exercise(pool :: PoolHandle) -> Unit!String do
  let project = Env.get_int("FIXTURE_PROJECT", 1)
  let org = Env.get("FIXTURE_ORG", "00000000-0000-0000-0000-000000000001")
  let snapshot = read_event_visibility(pool, org, project)?
  let pending = List.map(snapshot.pending, fn generation -> "#{generation}" end)
  println("pending=#{String.join(pending, ",")}")
  println("published=#{List.length(snapshot.published)}")
  let reader = ClickHouseEventReader {
    endpoint: Env.get("FIXTURE_CLICKHOUSE", ""),
    user: Env.get("FIXTURE_CLICKHOUSE_ROLE", "fixture_dash"),
    password: ""
  }
  let deletions = case Env.get("FIXTURE_DELETIONS", "") do
    "" -> EventDeletions.ExcludeRecords([])
    "project" -> EventDeletions.ProjectDeleted
    value when value == "large" || value == "at-limit" ->
      let size = if value == "large" do 1025 else 1024 end
      let records = for index in 0..size do
        U64.parse("1844674407370954#{1000 + index}")?
      end
      EventDeletions.ExcludeRecords(records)
    value -> EventDeletions.ExcludeRecords([U64.parse(value)?])
  end
  let journal = EventDeletionJournal {
    project_id: Env.get_int("FIXTURE_JOURNAL_PROJECT", project),
    deletions: deletions
  }
  let query = EventCountQuery {
    event_id: U64.parse(Env.get("FIXTURE_EVENT", ""))?,
    from_ms: Env.get_int("FIXTURE_MINUTE", 0),
    until_ms: Env.get_int("FIXTURE_MINUTE", 0) + 180000,
    env: None
  }
  let total = count_visible_events(reader, snapshot, journal, query)?
  println("total=#{U64.to_string(total)}")
  let labels = Env.get("FIXTURE_LABELS", "")
  if labels != "" do
    for label in String.split(labels, ",") do
      let count = count_visible_events(reader, snapshot, journal, %{query | env: Some(label)})?
      println("label|#{label}|#{U64.to_string(count)}")
    end
  end
  if Env.get("FIXTURE_BUCKETS", "yes") == "yes" do
    for bucket in snapshot.dirty do
      let bucket_query = EventCountQuery {
        event_id: bucket.event_id,
        from_ms: bucket.minute_ms,
        until_ms: bucket.minute_ms + 60000,
        env: Some(bucket.env)
      }
      let count = count_visible_events(reader, snapshot, journal, bucket_query)?
      println("bucket|#{U64.to_string(bucket.event_id)}|#{bucket.env}|#{bucket.minute_ms}|#{bucket.revision}|#{U64.to_string(count)}")
    end
  end
  Ok(())
end

fn main() do
  let pool = require(Pool.open(Env.get("FIXTURE_POSTGRES", ""), 1, 1, 3000))
  let result = exercise(pool)
  Pool.close(pool)
  require(result)
end
