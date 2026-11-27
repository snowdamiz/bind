from EventVisibility import EventDeletionJournal, EventDeletions, read_event_visibility
from Kinds.Entities.Entities import (
  EntitiesQuery,
  EntityEventBinding,
  EntityMeasure,
  EntitySlot,
  NumericAggregate,
  ResolvedEntity,
  compile_entities
)
from Logs import ClickHouseLogReader, scoped_log_request
from Options import compile_options
from QueryRelation import (
  QueryWindow,
  RelationSource,
  ReadFieldType,
  ReadFieldSlot,
  ResolvedReadField,
  ParserFieldEra
)

fn require<T>(result :: T!String) -> T do
  case result do
    Ok(value) -> value
    Err(error) ->
      panic(error)
      require(result)
  end
end

fn binding(event_id :: U64, key :: String) -> EntityEventBinding!String do
  let slot = case Env.get(key, "") do
    "actor" -> EntitySlot.Actor
    "account" -> EntitySlot.Account
    _ -> return Err("fixture received an invalid registry slot")
  end
  Ok(EntityEventBinding { event_id: event_id, slot: slot })
end

fn run(pool :: PoolHandle) -> String!String do
  let project = Env.get_int("FIXTURE_PROJECT", 0)
  let snapshot = read_event_visibility(pool, Env.get("FIXTURE_ORG", ""), project)?
  let base_ms = Env.get_int("FIXTURE_MINUTE", 0)
  let paid = U64.parse(Env.get("FIXTURE_PAID", ""))?
  let viewed = U64.parse(Env.get("FIXTURE_VIEWED", ""))?
  let paid_template = U64.parse(Env.get("FIXTURE_PAID_TEMPLATE", ""))?
  let viewed_template = U64.parse(Env.get("FIXTURE_VIEWED_TEMPLATE", ""))?
  let paid_binding = binding(paid, "FIXTURE_PAID_SLOT")?
  let viewed_binding = binding(viewed, "FIXTURE_VIEWED_SLOT")?
  let journal = EventDeletionJournal {
    project_id: project,
    deletions: case Env.get("FIXTURE_DELETE_PROJECT", "") do
      "yes" -> EventDeletions.ProjectDeleted
      _ -> EventDeletions.ExcludeRecords([U64.parse(Env.get("FIXTURE_REMOVED", ""))?])
    end
  }
  let nano_offset = Env.get_int("FIXTURE_NANO_OFFSET", 0)
  let start = base_ms * 1000000 + nano_offset
  let window = QueryWindow { from_ns: start, until_ns: start + 180000000000 }
  let query = EntitiesQuery {
    entity: ResolvedEntity {
      entity_id: Env.get("FIXTURE_ENTITY", ""),
      bindings: [paid_binding, viewed_binding]
    },
    fields: [
      ResolvedReadField {
        field_id: "fld_PaidAmount",
        event_id: paid,
        field_type: ReadFieldType.IntegerField,
        eras: [
          ParserFieldEra {
            template_id: paid_template,
            parser_version: 1,
            slot: ReadFieldSlot.FixedSlot(1)
          },
          ParserFieldEra {
            template_id: paid_template,
            parser_version: 3,
            slot: ReadFieldSlot.ExtraSlot
          }
        ]
      },
      ResolvedReadField {
        field_id: "fld_ViewDuration",
        event_id: viewed,
        field_type: ReadFieldType.FloatField,
        eras: [
          ParserFieldEra {
            template_id: viewed_template,
            parser_version: 1,
            slot: ReadFieldSlot.FixedSlot(1)
          }
        ]
      }
    ],
    measures: [
      EntityMeasure.Count,
      EntityMeasure.Numeric(NumericAggregate.Sum, 0),
      EntityMeasure.CountDistinct(1),
      EntityMeasure.Numeric(NumericAggregate.Average, 1),
      EntityMeasure.Numeric(NumericAggregate.Minimum, 1),
      EntityMeasure.Numeric(NumericAggregate.Maximum, 1),
      EntityMeasure.Numeric(NumericAggregate.P50, 1),
      EntityMeasure.Numeric(NumericAggregate.P90, 1),
      EntityMeasure.Numeric(NumericAggregate.P95, 1),
      EntityMeasure.Numeric(NumericAggregate.P99, 1),
      EntityMeasure.Rate
    ],
    rank_by: Env.get_int("FIXTURE_RANK_BY", 1),
    limit: Env.get_int("FIXTURE_LIMIT", 100)
  }
  let source = RelationSource.EventRows(snapshot, [paid, viewed])
  let compiled = if Env.get("FIXTURE_MODE", "") == "options" do
    compile_options(project, window, source, journal, query)?
  else
    let compiled = compile_entities(project, window, source, journal, query)?
    if compiled.entity_id != query.entity.entity_id do
      return Err("compiled query lost the stable entity ID")
    end
    compiled
  end
  let reader = ClickHouseLogReader {
    endpoint: Env.get("FIXTURE_CLICKHOUSE", ""),
    user: "fixture_entities",
    password: ""
  }
  let request = List.reduce(compiled.parameters,
    scoped_log_request(reader, compiled.project_id, 12000, 65536),
    fn request, parameter -> Http.query(request, parameter.name, parameter.value) end)
  let zoned = Http.query(request, "session_timezone", "America/Los_Angeles")
  let response = Http.send(Http.body(zoned, compiled.sql <> "\nFORMAT JSONEachRow"))?
  if response.status != 200 do
    return Err("entities fixture ClickHouse HTTP #{response.status}: #{response.body}")
  end
  Ok(String.trim(response.body))
end

fn main() do
  let pool = require(Pool.open(Env.get("FIXTURE_POSTGRES", ""), 1, 1, 3000))
  let result = run(pool)
  Pool.close(pool)
  println(require(result))
end
