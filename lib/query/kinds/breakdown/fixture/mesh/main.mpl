from EventVisibility import (
  EventDeletions,
  EventDeletionJournal,
  EventIdentity,
  EventVisibilitySnapshot,
  PublishedEventMember
)
from Kinds.Breakdown.Compiler import (
  BreakdownAggregation,
  BreakdownColumn,
  BreakdownComparison,
  BreakdownDirection,
  BreakdownFilter,
  BreakdownFormulaTerm,
  BreakdownMeasure,
  BreakdownMeasureExpression,
  BreakdownOrder,
  BreakdownPredicate,
  BreakdownSpec,
  BreakdownValue,
  compile_breakdown
)
from Logs import ClickHouseLogReader, scoped_log_request
from QueryRelation import (
  ParserFieldEra,
  QueryWindow,
  ReadFieldSlot,
  ReadFieldType,
  RelationSource,
  ResolvedReadField,
  ScopedRelation
)

fn field(id :: String,
  event :: U64,
  template :: U64,
  kind :: ReadFieldType,
  slot :: Int) -> ResolvedReadField do
  ResolvedReadField {
    field_id: id,
    event_id: event,
    field_type: kind,
    eras: [
      ParserFieldEra {
        template_id: template,
        parser_version: 1,
        slot: ReadFieldSlot.FixedSlot(slot)
      },
      ParserFieldEra { template_id: template, parser_version: 2, slot: ReadFieldSlot.ExtraSlot }
    ]
  }
end

fn aggregate(name :: String,
  op :: BreakdownAggregation,
  column :: Option<BreakdownColumn>,
  filters :: List<BreakdownFilter>) -> BreakdownMeasure do
  BreakdownMeasure {
    name: name,
    expression: BreakdownMeasureExpression.Aggregate(op, column, filters)
  }
end

fn formula(name :: String, terms :: List<BreakdownFormulaTerm>) -> BreakdownMeasure do
  BreakdownMeasure { name: name, expression: BreakdownMeasureExpression.Formula(terms) }
end

fn severity_at_least(value :: Int) -> BreakdownFilter do
  BreakdownFilter {
    column: BreakdownColumn.Severity,
    predicate: BreakdownPredicate.Compare(BreakdownComparison.Gte,
      BreakdownValue.IntegerValue(value))
  }
end

fn event_spec(mode :: String) -> BreakdownSpec do
  let segment = BreakdownColumn.RegistryField("fld_segment")
  let amount = Some(BreakdownColumn.RegistryField("fld_amount"))
  let customer = Some(BreakdownColumn.RegistryField("fld_customer"))
  let hot = [severity_at_least(17)]
  let total = aggregate("total", BreakdownAggregation.Count, None, [])
  let mean = aggregate("avg", BreakdownAggregation.Avg, amount, [])
  let filter = BreakdownFilter {
    column: BreakdownColumn.Service,
    predicate: BreakdownPredicate.Compare(BreakdownComparison.Eq,
      BreakdownValue.TextValue(Env.get("FIXTURE_SERVICE", "")))
  }
  let spec = BreakdownSpec {
    dimensions: [BreakdownColumn.Env, segment],
    filters: [filter],
    measures: [
      total,
      aggregate("distinct", BreakdownAggregation.CountDistinct, customer, []),
      aggregate("sum", BreakdownAggregation.Sum, amount, []),
      mean,
      aggregate("median", BreakdownAggregation.P50, amount, []),
      aggregate("min", BreakdownAggregation.Min, amount, []),
      aggregate("max", BreakdownAggregation.Max, amount, []),
      aggregate("p90", BreakdownAggregation.P90, amount, []),
      aggregate("p95", BreakdownAggregation.P95, amount, []),
      aggregate("p99", BreakdownAggregation.P99, amount, []),
      aggregate("hot", BreakdownAggregation.Count, None, hot),
      aggregate("rate", BreakdownAggregation.Rate, None, hot),
      formula("share",
        [
          BreakdownFormulaTerm.MeasureRef("hot"),
          BreakdownFormulaTerm.MeasureRef("total"),
          BreakdownFormulaTerm.Divide
        ]),
      formula("chained",
        [
          BreakdownFormulaTerm.MeasureRef("avg"),
          BreakdownFormulaTerm.Constant(2.0),
          BreakdownFormulaTerm.Add,
          BreakdownFormulaTerm.MeasureRef("share"),
          BreakdownFormulaTerm.Multiply,
          BreakdownFormulaTerm.Constant(1.0),
          BreakdownFormulaTerm.Subtract
        ]),
      formula("undefined",
        [
          BreakdownFormulaTerm.MeasureRef("total"),
          BreakdownFormulaTerm.Constant(0.0),
          BreakdownFormulaTerm.Divide
        ])
    ],
    order: BreakdownOrder.Measure("total", BreakdownDirection.Descending),
    top: 2,
    other_bucket: true
  }
  case mode do
    "all" -> %{spec | top: 500}
    "one" ->
      let rank = formula("rank",
        [
          BreakdownFormulaTerm.Constant(0.0),
          BreakdownFormulaTerm.MeasureRef("total"),
          BreakdownFormulaTerm.Subtract
        ])
      %{spec |
        dimensions: [BreakdownColumn.Env],
        measures: [total, rank],
        order: BreakdownOrder.Measure("rank", BreakdownDirection.Descending),
        other_bucket: false
      }
    "null" -> %{spec |
      dimensions: [segment],
      measures: [
        aggregate("high", BreakdownAggregation.Count, None, [severity_at_least(60)]),
        mean
      ],
      order: BreakdownOrder.Measure("high", BreakdownDirection.Descending),
      top: 1
    }
    "typed" ->
      let conditions = [
        BreakdownFilter { column: segment, predicate: BreakdownPredicate.Contains("ta") },
        BreakdownFilter {
          column: BreakdownColumn.RegistryField("fld_amount"),
          predicate: BreakdownPredicate.In([
            BreakdownValue.IntegerValue(10),
            BreakdownValue.IntegerValue(30)
          ])
        },
        BreakdownFilter {
          column: BreakdownColumn.RegistryField("fld_customer"),
          predicate: BreakdownPredicate.Exists
        },
        BreakdownFilter {
          column: BreakdownColumn.RegistryField("fld_ratio"),
          predicate: BreakdownPredicate.Compare(BreakdownComparison.Gt,
            BreakdownValue.FloatValue(1.25))
        },
        BreakdownFilter {
          column: BreakdownColumn.RegistryField("fld_flag"),
          predicate: BreakdownPredicate.Compare(BreakdownComparison.Eq,
            BreakdownValue.BoolValue(true))
        },
        BreakdownFilter {
          column: BreakdownColumn.RegistryField("fld_stamp"),
          predicate: BreakdownPredicate.Compare(BreakdownComparison.Gte,
            BreakdownValue.TimestampMillis(Env.get_int("FIXTURE_BASE_MS", 0)))
        }
      ]
      %{spec | dimensions: [segment], filters: [filter] ++ conditions, measures: [total]}
    "constant" ->
      let terms = [BreakdownFormulaTerm.Constant(2.0)]
      %{spec |
        dimensions: [BreakdownColumn.Env],
        measures: [formula("fixed", terms), formula("same", terms)],
        order: BreakdownOrder.Measure("fixed", BreakdownDirection.Descending)
      }
    "unknown-field" -> %{spec | dimensions: [BreakdownColumn.RegistryField("fld_missing")]}
    "wrong-type" -> %{spec |
      filters: [
        BreakdownFilter {
          column: segment,
          predicate: BreakdownPredicate.Compare(BreakdownComparison.Eq,
            BreakdownValue.IntegerValue(1))
        }
      ]
    }
    "invalid-measure" -> %{spec |
      measures: [aggregate("total", BreakdownAggregation.Sum, Some(segment), [])]
    }
    "invalid-reference" -> %{spec |
      measures: [formula("total", [BreakdownFormulaTerm.MeasureRef("total")])]
    }
    "invalid-formula" -> %{spec | measures: [formula("total", [BreakdownFormulaTerm.Divide])]}
    "invalid-top" -> %{spec | top: 0}
    "invalid-float" -> %{spec |
      measures: [formula("total", [BreakdownFormulaTerm.Constant(1.0e308 * 1.0e308)])]
    }
    _ -> spec
  end
end

fn fixture_query(mode :: String) -> ScopedRelation!String do
  let project = Env.get_int("FIXTURE_PROJECT", 1)
  let base = Env.get_int("FIXTURE_BASE_MS", 0)
  let start = base * 1000000 + 1
  let window = QueryWindow { from_ns: start, until_ns: start + 5000000000 }
  let template = U64.parse("9223372036854775807")?
  let event = U64.parse("9007199254740995")?
  let removed = U64.parse("9")?
  let journal = EventDeletionJournal {
    project_id: project,
    deletions: if mode == "deleted" do
      EventDeletions.ProjectDeleted
    else
      EventDeletions.ExcludeRecords([removed])
    end
  }
  if mode == "logs" do
    let spec = BreakdownSpec {
      dimensions: [BreakdownColumn.Service],
      filters: [
        BreakdownFilter {
          column: BreakdownColumn.TemplateId,
          predicate: BreakdownPredicate.Compare(BreakdownComparison.Eq,
            BreakdownValue.IdValue(template))
        }
      ],
      measures: [aggregate("logs", BreakdownAggregation.Count, Some(BreakdownColumn.Service), [])],
      order: BreakdownOrder.Measure("logs", BreakdownDirection.Descending),
      top: 2,
      other_bucket: false
    }
    return compile_breakdown(project, window, RelationSource.LogRows, journal, [], spec)
  end
  let sequence = U64.parse("1")?
  let old = EventIdentity {
    template_id: template,
    parser_version: 1,
    generation: 0,
    rec_seq: sequence
  }
  let replacement = %{old | parser_version: 2, generation: 7}
  let snapshot = EventVisibilitySnapshot {
    project_id: project,
    pending: [8],
    published: if project == 1 do
      [PublishedEventMember { current: replacement, prior: Some(old) }]
    else
      []
    end,
    dirty: []
  }
  let fields = [
    field("fld_segment", event, template, ReadFieldType.TextField, 1),
    field("fld_amount", event, template, ReadFieldType.IntegerField, 1),
    field("fld_customer", event, template, ReadFieldType.TextField, 2),
    field("fld_ratio", event, template, ReadFieldType.FloatField, 1),
    field("fld_flag", event, template, ReadFieldType.BoolField, 1),
    field("fld_stamp", event, template, ReadFieldType.TimestampField, 1)
  ]
  compile_breakdown(project,
    window,
    RelationSource.EventRows(snapshot, [event]),
    journal,
    fields,
    event_spec(mode))
end

fn run(mode :: String) -> Unit!String do
  let query = fixture_query(mode)?
  if Env.get("FIXTURE_CLICKHOUSE", "") == "" do
    println(String.trim(query.sql))
    println("-- parameters --")
    for parameter in query.parameters do
      println("#{parameter.name}=#{parameter.value}")
    end
    return Ok(())
  end
  let config = ClickHouseLogReader {
    endpoint: Env.get("FIXTURE_CLICKHOUSE", ""),
    user: "fixture_breakdown",
    password: ""
  }
  let request = List.reduce(query.parameters,
    scoped_log_request(config, query.project_id, 12000, 65536),
    fn request, parameter -> Http.query(request, parameter.name, parameter.value) end)
  let response = Http.send(Http.body(request, query.sql <> "\nFORMAT JSONEachRow"))?
  if response.status != 200 do
    return Err("ClickHouse HTTP #{response.status}: #{response.body}")
  end
  println(String.trim(response.body))
  Ok(())
end

fn main() do
  case run(Env.get("FIXTURE_MODE", "two")) do
    Ok(_) -> ()
    Err(error) -> panic(error)
  end
end
