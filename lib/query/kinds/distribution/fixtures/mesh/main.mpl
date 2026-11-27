from EventVisibility import (
  EventDeletionJournal,
  EventDeletions,
  EventIdentity,
  EventVisibilitySnapshot,
  PublishedEventMember
)
from Kinds.Distribution.Compile import DistributionOptions, compile_distribution
from Logs import ClickHouseLogReader, scoped_log_request
from QueryRelation import (
  ParserFieldEra,
  QueryWindow,
  ReadFieldSlot,
  ReadFieldType,
  RelationSource,
  ResolvedReadField
)

fn exercise() -> Unit!String do
  let project = Env.get_int("FIXTURE_PROJECT", 1)
  let event = U64.parse("101")?
  let second_event = U64.parse("102")?
  let template = U64.parse("501")?
  let current = EventIdentity {
    template_id: template,
    parser_version: 2,
    generation: 7,
    rec_seq: U64.parse("14")?
  }
  let published = if project == 1 do
    [
      PublishedEventMember {
        current: current,
        prior: Some(%{current | parser_version: 1, generation: 0})
      }
    ]
  else
    []
  end
  let snapshot = EventVisibilitySnapshot {
    project_id: project,
    pending: if project == 1 do
      [8]
    else
      []
    end,
    published: published,
    dirty: []
  }
  let deletions = if Env.get("FIXTURE_DELETE_PROJECT", "") == "yes" do
    EventDeletions.ProjectDeleted
  else
    EventDeletions.ExcludeRecords([U64.parse("16")?])
  end
  let journal = EventDeletionJournal {
    project_id: Env.get_int("FIXTURE_JOURNAL_PROJECT", project),
    deletions: deletions
  }
  let source = if Env.get("FIXTURE_SOURCE", "events") == "logs" do
    RelationSource.LogRows
  else
    RelationSource.EventRows(snapshot, [event, second_event])
  end
  let window = QueryWindow {
    from_ns: Env.get_int("FIXTURE_FROM_MS", 0) * 1000000,
    until_ns: Env.get_int("FIXTURE_UNTIL_MS", 60000) * 1000000
  }
  let field_type = case Env.get("FIXTURE_FIELD", "integer") do
    "float" -> ReadFieldType.FloatField
    "text" -> ReadFieldType.TextField
    _ -> ReadFieldType.IntegerField
  end
  let field = ResolvedReadField {
    field_id: Env.get("FIXTURE_FIELD_ID", "fld_value"),
    event_id: event,
    field_type: field_type,
    eras: [
      ParserFieldEra { template_id: template, parser_version: 1, slot: ReadFieldSlot.FixedSlot(1) },
      ParserFieldEra { template_id: template, parser_version: 2, slot: ReadFieldSlot.ExtraSlot }
    ]
  }
  let requested = Env.get("FIXTURE_QUANTILES", "7500,2500,5000,0,10000")
  let levels = if requested == "" do
    []
  else
    for level in String.split(requested, ",") do
      Option.ok_or(String.to_int(level), "invalid fixture quantile")?
    end
  end
  let options = DistributionOptions {
    buckets: Env.get_int("FIXTURE_BUCKETS", 4),
    quantile_bps: levels
  }
  let compiled = compile_distribution(project, window, source, journal, field, options)?
  let endpoint = Env.get("FIXTURE_CLICKHOUSE", "")
  if endpoint == "" do
    println(compiled.sql)
    return Ok(())
  end
  let reader = ClickHouseLogReader { endpoint: endpoint, user: "fixture_dash", password: "" }
  let request = List.reduce(compiled.parameters,
    scoped_log_request(reader, compiled.project_id, 12000, 32768),
    fn request, parameter -> Http.query(request, parameter.name, parameter.value) end)
  let sql = compiled.sql <> " FORMAT JSONEachRow"
  let response = Http.send(Http.body(request, sql))?
  if response.status != 200 do
    return Err("ClickHouse #{response.status}: #{response.body}")
  end
  println(String.trim(response.body))
  Ok(())
end

fn main() do
  case exercise() do
    Ok(_) -> ()
    Err(error) -> panic(error)
  end
end
