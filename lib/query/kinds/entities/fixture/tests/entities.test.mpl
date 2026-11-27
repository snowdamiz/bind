from EventVisibility import EventDeletionJournal, EventDeletions, EventVisibilitySnapshot
from Kinds.Entities.Entities import (
  CompiledEntities,
  EntitiesQuery,
  EntityEventBinding,
  EntityMeasure,
  EntitySlot,
  NumericAggregate,
  ResolvedEntity,
  compile_entities
)
from QueryRelation import (
  QueryWindow,
  RelationSource,
  ReadFieldType,
  ReadFieldSlot,
  ResolvedReadField,
  ParserFieldEra
)

fn id(value :: String) -> U64 do
  case U64.parse(value) do
    Ok(parsed) -> parsed
    Err(message) ->
      panic(message)
      id(value)
  end
end

fn window() -> QueryWindow do
  QueryWindow { from_ns: 1000001, until_ns: 4000001 }
end

fn journal() -> EventDeletionJournal do
  EventDeletionJournal { project_id: 7, deletions: EventDeletions.ExcludeRecords([id("29")]) }
end

fn source() -> RelationSource do
  let snapshot = EventVisibilitySnapshot { project_id: 7, pending: [4], published: [], dirty: [] }
  RelationSource.EventRows(snapshot, [id("9007199254740993"), id("42")])
end

fn query() -> EntitiesQuery do
  EntitiesQuery {
    entity: ResolvedEntity {
      entity_id: "ent_Viewer",
      bindings: [
        EntityEventBinding { event_id: id("9007199254740993"), slot: EntitySlot.Actor },
        EntityEventBinding { event_id: id("42"), slot: EntitySlot.Account }
      ]
    },
    fields: [
      ResolvedReadField {
        field_id: "fld_Amount",
        event_id: id("9007199254740993"),
        field_type: ReadFieldType.IntegerField,
        eras: [
          ParserFieldEra {
            template_id: id("90"),
            parser_version: 1,
            slot: ReadFieldSlot.FixedSlot(2)
          }
        ]
      }
    ],
    measures: [EntityMeasure.Count, EntityMeasure.Numeric(NumericAggregate.Sum, 0)],
    rank_by: 1,
    limit: 50
  }
end

fn expect_error(result :: CompiledEntities!String, expected :: String) do
  case result do
    Err(message) -> assert_eq(message, expected)
    Ok(_) -> assert(false)
  end
end

test("entities composes golden SQL and typed parameters over the scoped relation") do
  case compile_entities(7, window(), source(), journal(), query()) do
    Err(message) -> panic(message)
    Ok(compiled) ->
      assert_eq(compiled.entity_id, "ent_Viewer")
      assert_eq(compiled.project_id, 7)
      assert_eq(List.map(compiled.parameters, fn param -> "#{param.name}=#{param.value}" end),
        [
          "param_read_from=2",
          "param_read_until=5",
          "param_entities_actor_events=[9007199254740993]",
          "param_entities_limit=50"
        ])
      assert_eq(compiled.sql,
        """
WITH if(has({entities_actor_events:Array(UInt64)}, event_id), actor, account) AS entity_value
SELECT entity_value, count() AS m0, sumOrNull(f0) AS m1
FROM (
SELECT ts, rec_seq, event_id, template_id, env, service, release, severity, actor, account, if(event_id = 9007199254740993, multiIf(template_id = 90 AND parser_version = 1, i02, CAST(NULL AS Nullable(Int64))), CAST(NULL AS Nullable(Int64))) AS f0
FROM bind.events
WHERE (project_id = 7 AND rec_seq NOT IN (29) AND gen NOT IN (4) AND (gen = 0 OR (edge = 0 AND 0)) AND (edge != 0 OR 1)) AND event_id IN (9007199254740993,42)
  AND ts >= fromUnixTimestamp64Milli({read_from:Int64}, 'UTC')
  AND ts < fromUnixTimestamp64Milli({read_until:Int64}, 'UTC')
) AS scoped
WHERE entity_value != ''
GROUP BY entity_value
ORDER BY m1 DESC NULLS LAST, entity_value ASC
LIMIT {entities_limit:UInt32}
""")
  end
end

test("entities rejects a source without exactly one mapping per event") do
  let valid = query()
  let entity = valid.entity
  let first = List.head(entity.bindings)
  let foreign = %{first | event_id: id("43")}
  expect_error(compile_entities(7, window(), RelationSource.LogRows, journal(), valid),
    "entities requires an event source")
  for bindings in [[first, first], [first, foreign]] do
    let invalid_entity = %{entity | bindings: bindings}
    expect_error(compile_entities(7,
        window(),
        source(),
        journal(),
        %{valid | entity: invalid_entity}),
      "entity bindings must match the selected event types exactly")
  end
  let incomplete = %{entity | bindings: [first]}
  expect_error(compile_entities(7, window(), source(), journal(), %{valid | entity: incomplete}),
    "entities requires one binding for each of 1 to 64 event types")
end

test("entities rejects invalid measure references, limits and deletion scopes") do
  let valid = query()
  expect_error(compile_entities(7, window(), source(), journal(), %{valid | rank_by: 2}),
    "entities requires 1 to 32 measures and a valid ranking index")
  expect_error(compile_entities(7, window(), source(), journal(), %{valid | limit: 10001}),
    "entities result limit must be between 1 and 10000")
  let missing = %{valid | measures: [EntityMeasure.Count, EntityMeasure.CountDistinct(1)]}
  expect_error(compile_entities(7, window(), source(), journal(), missing),
    "entity measure field is outside the projected registry fields")
  let field = List.head(valid.fields)
  let text_field = %{field | field_type: ReadFieldType.TextField}
  expect_error(compile_entities(7, window(), source(), journal(), %{valid | fields: [text_field]}),
    "entity numeric measure requires an integer or float field")
  let foreign_journal = %{journal() | project_id: 8}
  expect_error(compile_entities(7, window(), source(), foreign_journal, valid),
    "query and deletion journal require the same authorized project")
end
