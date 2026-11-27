from EventVisibility import (
  EventDeletionJournal,
  EventDeletions,
  EventVisibilitySnapshot,
  read_event_visibility
)
from Events import ClickHouseEventReader, EventCountQuery, count_visible_events
from Logs import ClickHouseLogReader, scoped_log_request
from QueryRelation import (
  QueryWindow,
  RelationSource,
  ReadFieldType,
  ReadFieldSlot,
  ResolvedReadField,
  ParserFieldEra,
  compile_relation
)

fn require<T>(result :: T!String) -> T do
  case result do
    Ok(value) -> value
    Err(error) ->
      panic(error)
      require(result)
  end
end

fn check_relation(reader :: ClickHouseEventReader,
  snapshot :: EventVisibilitySnapshot,
  journal :: EventDeletionJournal,
  query :: EventCountQuery,
  total :: U64) -> Unit!String do
  let config = ClickHouseLogReader {
    endpoint: reader.endpoint,
    user: reader.user,
    password: reader.password
  }
  let window = QueryWindow { from_ns: query.from_ms * 1000000, until_ns: query.until_ms * 1000000 }
  let field = ResolvedReadField {
    field_id: "fld_probe",
    event_id: query.event_id,
    field_type: ReadFieldType.IntegerField,
    eras: [
      ParserFieldEra {
        template_id: U64.parse("9223372036854775807")?,
        parser_version: 1,
        slot: ReadFieldSlot.FixedSlot(1)
      },
      ParserFieldEra {
        template_id: U64.parse("9223372036854775807")?,
        parser_version: 2,
        slot: ReadFieldSlot.ExtraSlot
      }
    ]
  }
  let relation = compile_relation(snapshot.project_id,
    window,
    RelationSource.EventRows(snapshot, [query.event_id]),
    journal,
    [field])?
  let request = List.reduce(relation.parameters,
    scoped_log_request(config, relation.project_id, 12000, 4096),
    fn result, parameter -> Http.query(result, parameter.name, parameter.value) end)
  let sql = "SELECT count(), count(f0), sum(f0) FROM (#{relation.sql}) FORMAT TabSeparatedRaw"
  let response = Http.send(Http.body(request, sql))?
  let measured = String.split(String.trim(response.body), "\t")
  if response.status != 200
    || List.length(measured) != 3
    || List.head(measured) != U64.to_string(total) do
    return Err("compiled relation differs from the visible base event count: #{response.body}")
  end
  let expected = Env.get("FIXTURE_RELATION_FIELDS", "")
  if expected != "" && String.join(List.drop(measured, 1), "/") != expected do
    return Err("compiled relation differs from the resolved event slot values: #{response.body}")
  end
  Ok(())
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
      let size = if value == "large" do
        1025
      else
        1024
      end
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
  check_relation(reader, snapshot, journal, query, total)?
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
