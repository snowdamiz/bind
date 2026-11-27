from EventVisibility import (
  EventDeletionJournal,
  EventDeletions,
  EventIdentity,
  EventVisibilitySnapshot,
  PublishedEventMember
)
from QueryRelation import (
  ParserFieldEra,
  QueryWindow,
  ReadFieldSlot,
  ReadFieldType,
  RelationSource,
  ResolvedReadField
)
from Kinds.Scalar.Expressions import (
  ScalarAggregate,
  ScalarColumn,
  ScalarComparison,
  ScalarFilter,
  ScalarFormulaTerm,
  ScalarMeasure,
  ScalarMeasureBody,
  ScalarValue
)
from Kinds.Scalar.Scalar import ScalarComparisonPeriod, ScalarQuery, ScalarScope

pub fn require<T>(result :: T!String) -> T do
  case result do
    Ok(value) -> value
    Err(message) ->
      panic(message)
      require(result)
  end
end

pub fn journal(project :: Int, decision :: EventDeletions) -> EventDeletionJournal do
  EventDeletionJournal { project_id: project, deletions: decision }
end

pub fn log_scope(project :: Int, split :: Int) -> ScalarScope do
  ScalarScope {
    project_id: project,
    window: QueryWindow { from_ns: split, until_ns: split + 2000000000 },
    source: RelationSource.LogRows,
    journal: journal(project, EventDeletions.ExcludeRecords([require(U64.parse("74"))])),
    fields: []
  }
end

fn identity(template :: U64, version :: Int, generation :: Int, seq :: U64) -> EventIdentity do
  EventIdentity {
    template_id: template,
    parser_version: version,
    generation: generation,
    rec_seq: seq
  }
end

pub fn event_scope(project :: Int, split :: Int) -> ScalarScope do
  let event = require(U64.parse("9007199254741027"))
  let template = require(U64.parse("9223372036854775807"))
  let replaced = require(U64.parse("18446744073709551615"))
  let published = if project == 1 do
    [
      PublishedEventMember {
        current: identity(template, 2, 3, replaced),
        prior: Some(identity(template, 1, 0, replaced))
      }
    ]
  else
    []
  end
  let snapshot = EventVisibilitySnapshot {
    project_id: project,
    pending: [7],
    published: published,
    dirty: []
  }
  let amount = ResolvedReadField {
    field_id: "fld_amount",
    event_id: event,
    field_type: ReadFieldType.IntegerField,
    eras: [
      ParserFieldEra { template_id: template, parser_version: 1, slot: ReadFieldSlot.FixedSlot(1) },
      ParserFieldEra { template_id: template, parser_version: 2, slot: ReadFieldSlot.ExtraSlot }
    ]
  }
  %{log_scope(project, split) |
    source: RelationSource.EventRows(snapshot, [event]),
    fields: [amount]
  }
end

pub fn aggregate(name :: String,
  op :: ScalarAggregate,
  column :: Option<ScalarColumn>,
  filters :: List<ScalarFilter>) -> ScalarMeasure do
  ScalarMeasure { name: name, body: ScalarMeasureBody.Aggregate(op, column, filters) }
end

pub fn formula(name :: String, expression :: List<ScalarFormulaTerm>) -> ScalarMeasure do
  ScalarMeasure { name: name, body: ScalarMeasureBody.Formula(expression) }
end

pub fn text_eq(column :: ScalarColumn, value :: String) -> ScalarFilter do
  ScalarFilter.Compare(column, ScalarComparison.Eq, ScalarValue.TextValue(value))
end

pub fn marker() -> String do
  "deploy'\\\t\n雪"
end

pub fn event_query() -> ScalarQuery do
  let amount = ScalarColumn.Field("fld_amount")
  let single = [text_eq(ScalarColumn.Release, marker())]
  let absent = [text_eq(ScalarColumn.Release, "no-field")]
  ScalarQuery {
    measures: [
      formula("double_rate",
        [
          ScalarFormulaTerm.Reference("error_share"),
          ScalarFormulaTerm.Constant(2.0),
          ScalarFormulaTerm.Multiply
        ]),
      aggregate("total", ScalarAggregate.Count, None, []),
      aggregate("errors",
        ScalarAggregate.Count,
        None,
        [
          ScalarFilter.Compare(ScalarColumn.Severity,
            ScalarComparison.Gte,
            ScalarValue.SeverityValue(17))
        ]),
      formula("error_share",
        [
          ScalarFormulaTerm.Reference("errors"),
          ScalarFormulaTerm.Reference("total"),
          ScalarFormulaTerm.Divide
        ]),
      aggregate("sum", ScalarAggregate.Sum, Some(amount), []),
      aggregate("amount_count", ScalarAggregate.Count, Some(amount), []),
      aggregate("distinct", ScalarAggregate.Distinct, Some(amount), []),
      aggregate("avg", ScalarAggregate.Average, Some(amount), []),
      aggregate("min", ScalarAggregate.Min, Some(amount), []),
      aggregate("max", ScalarAggregate.Max, Some(amount), []),
      aggregate("p50", ScalarAggregate.P50, Some(amount), single),
      aggregate("p90", ScalarAggregate.P90, Some(amount), single),
      aggregate("p95", ScalarAggregate.P95, Some(amount), single),
      aggregate("p99", ScalarAggregate.P99, Some(amount), single),
      aggregate("rate", ScalarAggregate.Rate, None, []),
      aggregate("absent", ScalarAggregate.Sum, Some(amount), absent),
      aggregate("absent_distinct", ScalarAggregate.Distinct, Some(amount), absent),
      aggregate("test_filter",
        ScalarAggregate.Count,
        None,
        [
          ScalarFilter.In(amount, [ScalarValue.IntegerValue(10), ScalarValue.IntegerValue(30)]),
          ScalarFilter.Exists(amount),
          ScalarFilter.Contains(ScalarColumn.Release, "'\\\t\n"),
          ScalarFilter.Compare(amount, ScalarComparison.Lt, ScalarValue.IntegerValue(20))
        ]),
      formula("subtracted",
        [
          ScalarFormulaTerm.Reference("errors"),
          ScalarFormulaTerm.Reference("total"),
          ScalarFormulaTerm.Subtract
        ]),
      formula("added",
        [
          ScalarFormulaTerm.Reference("error_share"),
          ScalarFormulaTerm.Constant(1.25),
          ScalarFormulaTerm.Add
        ])
    ],
    filters: [text_eq(ScalarColumn.Env, "production")],
    comparison: ScalarComparisonPeriod.PreviousPeriod
  }
end

pub fn log_query() -> ScalarQuery do
  ScalarQuery {
    measures: [
      aggregate("total", ScalarAggregate.Count, None, []),
      aggregate("errors",
        ScalarAggregate.Count,
        None,
        [
          ScalarFilter.Compare(ScalarColumn.Severity,
            ScalarComparison.Gte,
            ScalarValue.SeverityValue(17))
        ]),
      formula("ratio",
        [
          ScalarFormulaTerm.Reference("errors"),
          ScalarFormulaTerm.Reference("total"),
          ScalarFormulaTerm.Divide
        ])
    ],
    filters: [text_eq(ScalarColumn.Env, marker())],
    comparison: ScalarComparisonPeriod.PreviousPeriod
  }
end

pub fn typed_scope(split :: Int) -> ScalarScope do
  let scope = event_scope(1, split)
  let sample = List.head(scope.fields)
  let event = require(U64.parse("9007199254741028"))
  let extras = [
    ("fld_float", ReadFieldType.FloatField),
    ("fld_bool", ReadFieldType.BoolField),
    ("fld_timestamp", ReadFieldType.TimestampField),
    ("fld_text", ReadFieldType.TextField),
    ("fld_json", ReadFieldType.JsonField)
  ]
  let fields = for (id, kind) in extras do
    %{sample | field_id: id, event_id: event, field_type: kind, eras: List.drop(sample.eras, 1)}
  end
  let snapshot = EventVisibilitySnapshot { project_id: 1, pending: [], published: [], dirty: [] }
  %{scope |
    fields: [%{sample | event_id: event}] ++ fields,
    source: RelationSource.EventRows(snapshot, [event])
  }
end

pub fn typed_query() -> ScalarQuery do
  let amount = ScalarColumn.Field("fld_amount")
  let reading = ScalarColumn.Field("fld_float")
  let selected = [
    ScalarFilter.In(ScalarColumn.Field("fld_bool"), [ScalarValue.BoolValue(true)]),
    ScalarFilter.Compare(ScalarColumn.Field("fld_timestamp"),
      ScalarComparison.Lte,
      ScalarValue.TimestampMillis(1)),
    ScalarFilter.Compare(reading, ScalarComparison.Gt, ScalarValue.FloatValue(0.5)),
    ScalarFilter.Compare(ScalarColumn.Field("fld_text"),
      ScalarComparison.Ne,
      ScalarValue.TextValue("other")),
    text_eq(ScalarColumn.Field("fld_json"), "{\"active\":true}")
  ]
  ScalarQuery {
    measures: [
      aggregate("wide_sum", ScalarAggregate.Sum, Some(amount), []),
      aggregate("wide_avg", ScalarAggregate.Average, Some(amount), []),
      aggregate("finite_sum", ScalarAggregate.Sum, Some(reading), []),
      aggregate("selected", ScalarAggregate.Count, None, selected),
      formula("overflow",
        [
          ScalarFormulaTerm.Constant(1.0e308),
          ScalarFormulaTerm.Constant(2.0),
          ScalarFormulaTerm.Multiply
        ])
    ],
    filters: [],
    comparison: ScalarComparisonPeriod.CurrentOnly
  }
end
