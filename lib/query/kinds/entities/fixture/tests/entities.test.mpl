from EventVisibility import EventDeletionJournal, EventDeletions, EventVisibilitySnapshot
from Kinds.Breakdown.Compiler import (
  BreakdownColumn, BreakdownComparison, BreakdownFilter, BreakdownPredicate, BreakdownValue
)
from Kinds.Entities.Entities import (
  CompiledEntities,
  EntitiesAggregation,
  EntitiesDirection,
  EntitiesMeasure,
  EntitiesMeasureBody,
  EntitiesOrder,
  EntitiesQuery,
  EntitiesSpec,
  EntitiesTarget,
  EntityEventBinding,
  EntityMeasure,
  EntitySlot,
  NumericAggregate,
  ResolvedEntity,
  compile_entities,
  compile_entities_options
)
from Kinds.Scalar.Expressions import ScalarFormulaTerm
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

fn options() -> EntitiesSpec do
  EntitiesSpec {
    entity: EntitiesTarget.Registry(query().entity),
    measures: [EntitiesMeasure {
      name: "events",
      body: EntitiesMeasureBody.Aggregate(EntitiesAggregation.RowCount, [])
    }],
    filters: [BreakdownFilter {
      column: BreakdownColumn.RegistryField("fld_Amount"),
      predicate: BreakdownPredicate.Compare(BreakdownComparison.Gte, BreakdownValue.IntegerValue(5))
    }],
    order: Some(EntitiesOrder.LastSeen(EntitiesDirection.Ascending)),
    limit: 10,
    compare_previous: true
  }
end

fn compile_options(spec :: EntitiesSpec) -> CompiledEntities!String do
  compile_entities_options(7, window(), source(), journal(), query().fields, spec)
end

test("entities options compose golden SQL for one authorized scan and two windows") do
  case compile_options(options()) do
    Err(message) -> panic(message)
    Ok(compiled) ->
      assert_eq(compiled.entity_id, "ent_Viewer")
      assert_eq(compiled.project_id, 7)
      assert_eq(List.map(compiled.parameters, fn param -> "#{param.name}=#{param.value}" end), [
        "param_read_from=-1",
        "param_read_until=5",
        "param_entities_actor_events=[9007199254740993]",
        "param_entities_split_ns=1000001",
        "param_ent_filter_0=5",
        "param_entities_limit=10"
      ])
      assert_eq(compiled.sql, """
SELECT entity_value, first_seen, last_seen,
  a0 AS m0,
  if(previous_count > 0, pa0, NULL) AS pm0
FROM (
  WITH if(has({entities_actor_events:Array(UInt64)}, event_id), actor, account) AS entity_value, ts >= fromUnixTimestamp64Nano({entities_split_ns:Int64}, 'UTC') AS in_current
  SELECT entity_value, minIf(ts, in_current) AS first_seen,
    maxIf(ts, in_current) AS last_seen,
    countIf(NOT in_current) AS previous_count,
    countIf(in_current AND (1)) AS a0, countIf(NOT in_current AND (1)) AS pa0
  FROM (
SELECT ts, rec_seq, event_id, template_id, env, service, release, severity, actor, account, if(event_id = 9007199254740993, multiIf(template_id = 90 AND parser_version = 1, i02, CAST(NULL AS Nullable(Int64))), CAST(NULL AS Nullable(Int64))) AS f0
FROM bind.events
WHERE (project_id = 7 AND rec_seq NOT IN (29) AND gen NOT IN (4) AND (gen = 0 OR (edge = 0 AND 0)) AND (edge != 0 OR 1)) AND event_id IN (9007199254740993,42)
  AND ts >= fromUnixTimestamp64Milli({read_from:Int64}, 'UTC')
  AND ts < fromUnixTimestamp64Milli({read_until:Int64}, 'UTC')
  ) AS scoped
  WHERE entity_value != '' AND (f0 >= {ent_filter_0:Int64})
  GROUP BY entity_value
  HAVING countIf(in_current) > 0
) AS entity_measures
ORDER BY last_seen ASC NULLS LAST, entity_value ASC
LIMIT {entities_limit:UInt32}
""")
  end
end

test("entities options reject unresolved, mistyped and out-of-scope requests") do
  let spec = options()
  let filter = List.head(spec.filters)
  let foreign = %{filter | column: BreakdownColumn.RegistryField("fld_Unknown")}
  let bad_type = %{filter | predicate: BreakdownPredicate.Compare(BreakdownComparison.Eq, BreakdownValue.TextValue("5"))}
  expect_error(compile_options(%{spec | filters: [foreign]}), "entities field is outside the authorized relation")
  expect_error(compile_options(%{spec | filters: [bad_type]}), "breakdown parameter does not match the resolved column type")
  expect_error(compile_options(%{spec | limit: 501}), "entities result limit must be between 1 and 500")
  expect_error(compile_options(%{spec | order: Some(EntitiesOrder.Measure("missing", EntitiesDirection.Descending))}),
    "entities sort must name a measure or a seen timestamp")
  let events = List.head(spec.measures)
  expect_error(compile_options(%{spec | measures: [events, events]}),
    "entities requires 1 to 16 unique measure names in snake case")
  let unsafe = QueryWindow { from_ns: -9_223_372_036_854_775_808, until_ns: -1 }
  expect_error(compile_entities_options(7, unsafe, source(), journal(), query().fields, spec),
    "entities previous period starts outside Int64 nanoseconds")
  let foreign_snapshot = EventVisibilitySnapshot { project_id: 8, pending: [], published: [], dirty: [] }
  expect_error(compile_entities_options(7, window(),
      RelationSource.EventRows(foreign_snapshot, [id("9007199254740993"), id("42")]), journal(), query().fields, spec),
    "event relation requires 1 to 64 event IDs for the authorized project")
end

test("entities options reject invalid and cyclic formula dependencies") do
  let spec = options()
  let first = EntitiesMeasure {
    name: "first", body: EntitiesMeasureBody.Formula([ScalarFormulaTerm.Reference("second")])
  }
  let second = EntitiesMeasure {
    name: "second", body: EntitiesMeasureBody.Formula([ScalarFormulaTerm.Reference("first")])
  }
  expect_error(compile_options(%{spec | measures: [first]}), "scalar formula references an unknown measure")
  expect_error(compile_options(%{spec | measures: [first, second]}), "scalar formula is cyclic or exceeds 128 expanded terms")
end
