from EventVisibility import (
  EventDeletionJournal,
  EventDeletions,
  EventIdentity,
  EventVisibilitySnapshot,
  PublishedEventMember
)
from Logs import ClickHouseLogReader, scoped_log_request
from QueryRelation import (
  ParserFieldEra,
  QueryWindow,
  ReadFieldSlot,
  ReadFieldType,
  RelationSource,
  ResolvedReadField
)
from Kinds.Series.Series import (
  CompiledSeries,
  SeriesAggregation,
  SeriesArithmetic,
  SeriesColumn,
  SeriesComparison,
  SeriesFilter,
  SeriesFormulaTerm,
  SeriesInterval,
  SeriesMeasure,
  SeriesPeriods,
  SeriesQuery,
  SeriesValue,
  compile_series
)

fn require<T>(result :: T!String) -> T do
  case result do
    Ok(value) -> value
    Err(message) ->
      panic(message)
      require(result)
  end
end

fn day() -> Int do
  86400000000000
end

fn amount() -> SeriesColumn do
  SeriesColumn.Field("fld_01JD8Q2M9B")
end

fn tier() -> SeriesColumn do
  SeriesColumn.Field("fld_tier")
end

fn total() -> SeriesMeasure do
  SeriesMeasure.Aggregate("total", SeriesAggregation.Count, None, [])
end

fn production() -> SeriesFilter do
  SeriesFilter.Compare(SeriesColumn.Env, SeriesComparison.Eq, SeriesValue.Text("production"))
end

fn errors() -> List<SeriesFilter> do
  [SeriesFilter.Compare(SeriesColumn.Severity, SeriesComparison.Gte, SeriesValue.Integer(17))]
end

fn seven_day(anchor :: Int) -> SeriesQuery do
  let ops = [SeriesAggregation.Sum, SeriesAggregation.Avg,
    SeriesAggregation.Min, SeriesAggregation.Max, SeriesAggregation.P50, SeriesAggregation.P90,
    SeriesAggregation.P95, SeriesAggregation.P99]
  let numeric = for index in 0..List.length(ops) do
    SeriesMeasure.Aggregate("numeric-#{index}", List.get(ops, index), Some(amount()), [])
  end
  SeriesQuery {
    window: QueryWindow { from_ns: anchor - 6 * day(), until_ns: anchor + day() },
    interval: SeriesInterval.Auto,
    periods: SeriesPeriods.Current,
    group_by: [SeriesColumn.Service, tier()],
    filters: [production()],
    measures: [
      total(),
      SeriesMeasure.Aggregate("errors", SeriesAggregation.Count, None, errors()),
      SeriesMeasure.Aggregate("values", SeriesAggregation.Count, Some(amount()), []),
      SeriesMeasure.Aggregate("distinct", SeriesAggregation.CountDistinct, Some(amount()), [])
    ] ++ numeric ++ [
      SeriesMeasure.Aggregate("error amount", SeriesAggregation.Sum, Some(amount()),
        errors() ++ [SeriesFilter.Exists(amount())])
    ]
  }
end

fn example(anchor :: Int) -> SeriesQuery do
  SeriesQuery {
    window: QueryWindow { from_ns: anchor - 29 * day(), until_ns: anchor + day() },
    interval: SeriesInterval.Auto,
    periods: SeriesPeriods.PreviousPeriod,
    group_by: [],
    filters: [production()],
    measures: [
      SeriesMeasure.Aggregate("revenue", SeriesAggregation.Sum, Some(amount()), []),
      SeriesMeasure.Aggregate("orders", SeriesAggregation.Count, None, []),
      SeriesMeasure.Formula("aov", [
        SeriesFormulaTerm.MeasureRef("revenue"), SeriesFormulaTerm.MeasureRef("orders"),
        SeriesFormulaTerm.Operation(SeriesArithmetic.Divide)
      ])
    ]
  }
end

fn logs(anchor :: Int) -> SeriesQuery do
  SeriesQuery {
    window: QueryWindow { from_ns: anchor + 500000000, until_ns: anchor + 2000000000 },
    interval: SeriesInterval.Seconds(1),
    periods: SeriesPeriods.PreviousPeriod,
    group_by: [SeriesColumn.Severity],
    filters: [
      SeriesFilter.Contains(SeriesColumn.Service, "api"),
      SeriesFilter.Compare(SeriesColumn.Release, SeriesComparison.Eq, SeriesValue.Text("x'\\\t\n雪")),
      SeriesFilter.In(SeriesColumn.Severity, [SeriesValue.Integer(17), SeriesValue.Integer(9)])
    ],
    measures: [
      total(),
      SeriesMeasure.Aggregate("error rate", SeriesAggregation.Rate, None, errors()),
      SeriesMeasure.Aggregate("errors", SeriesAggregation.Count, None, errors()),
      SeriesMeasure.Formula("divide by zero", [
        SeriesFormulaTerm.MeasureRef("total"), SeriesFormulaTerm.Constant(0.0),
        SeriesFormulaTerm.Operation(SeriesArithmetic.Divide)
      ]),
      SeriesMeasure.Formula("earlier and later", [
        SeriesFormulaTerm.MeasureRef("scaled"), SeriesFormulaTerm.MeasureRef("total"),
        SeriesFormulaTerm.Operation(SeriesArithmetic.Add)
      ]),
      SeriesMeasure.Formula("scaled", [
        SeriesFormulaTerm.MeasureRef("total"), SeriesFormulaTerm.Constant(1.0),
        SeriesFormulaTerm.Operation(SeriesArithmetic.Subtract),
        SeriesFormulaTerm.Constant(2.0), SeriesFormulaTerm.Operation(SeriesArithmetic.Multiply)
      ])
    ]
  }
end

fn event_id() -> U64 do
  require(U64.parse("9007199254740995"))
end

fn template_id() -> U64 do
  require(U64.parse("9223372036854775807"))
end

fn field(id :: String, kind :: ReadFieldType) -> ResolvedReadField do
  ResolvedReadField {
    field_id: id,
    event_id: event_id(),
    field_type: kind,
    eras: [
      ParserFieldEra { template_id: template_id(), parser_version: 1, slot: ReadFieldSlot.FixedSlot(1) },
      ParserFieldEra { template_id: template_id(), parser_version: 2, slot: ReadFieldSlot.ExtraSlot }
    ]
  }
end

fn event_source(project :: Int) -> RelationSource do
  let (pending, published) = if project == 1 do
    let prior = EventIdentity {
      template_id: template_id(), parser_version: 1, generation: 0, rec_seq: require(U64.parse("2"))
    }
    let current = %{prior | parser_version: 2, generation: 2}
    ([3], [PublishedEventMember { current: current, prior: Some(prior) }])
  else
    ([], [])
  end
  let snapshot = EventVisibilitySnapshot { project_id: project, pending: pending, published: published, dirty: [] }
  RelationSource.EventRows(snapshot, [event_id()])
end

fn event_query(project :: Int, deletions :: EventDeletions, query :: SeriesQuery) -> CompiledSeries!String do
  let journal = EventDeletionJournal { project_id: project, deletions: deletions }
  let fields = [field("fld_01JD8Q2M9B", ReadFieldType.IntegerField), field("fld_tier", ReadFieldType.TextField)]
  compile_series(project, event_source(project), journal, fields, query)
end

fn log_query(query :: SeriesQuery) -> CompiledSeries!String do
  let journal = EventDeletionJournal {
    project_id: 1, deletions: EventDeletions.ExcludeRecords([require(U64.parse("5"))])
  }
  compile_series(1, RelationSource.LogRows, journal, [], query)
end

fn expect_error(result :: CompiledSeries!String, expected :: String) -> Unit do
  case result do
    Err(message) ->
      if message != expected do
        panic("expected #{expected}, got #{message}")
      end
    Ok(_) -> panic("expected rejection: #{expected}")
  end
end

fn reject_invalid(anchor :: Int) -> Unit do
  let valid = logs(anchor)
  expect_error(log_query(%{valid | interval: SeriesInterval.Seconds(0)}),
    "series interval must be 1 second to 14 days and yield at most 1000 buckets")
  let wide = QueryWindow { from_ns: anchor, until_ns: anchor + 397 * day() }
  expect_error(log_query(%{valid | window: wide}),
    "series requires a nonempty UTC window of at most 396 days from the Unix epoch")
  expect_error(log_query(%{valid | group_by: [SeriesColumn.Field("s01 FROM bind.events")]}),
    "series field requires an authorized relation projection")
  expect_error(log_query(%{valid | filters: [
    SeriesFilter.Compare(SeriesColumn.Severity, SeriesComparison.Eq, SeriesValue.Text("17"))
  ]}), "series filter value does not match the column type")
  expect_error(log_query(%{valid | measures: [
    SeriesMeasure.Formula("a", [SeriesFormulaTerm.MeasureRef("b")]),
    SeriesMeasure.Formula("b", [SeriesFormulaTerm.MeasureRef("a")])
  ]}), "series formula contains a measure cycle")
  expect_error(log_query(%{valid | measures: [
    SeriesMeasure.Formula("a", [SeriesFormulaTerm.MeasureRef("missing")])
  ]}), "series formula references an unknown measure")
  expect_error(log_query(%{valid | measures: [
    SeriesMeasure.Formula("a", [SeriesFormulaTerm.Constant(1.0 / 0.0)])
  ]}), "series numeric value must be finite")
  expect_error(log_query(%{valid | measures: [
    SeriesMeasure.Formula("a", [SeriesFormulaTerm.Operation(SeriesArithmetic.Add)])
  ]}), "series postfix formula operator needs two operands")
  expect_error(log_query(%{valid | measures: [
    SeriesMeasure.Formula("a", [SeriesFormulaTerm.Constant(1.0), SeriesFormulaTerm.Constant(2.0)])
  ]}), "series postfix formula must produce one result")
end

fn print_golden(query :: CompiledSeries) -> Unit do
  println("-- interval_seconds = #{query.interval_seconds}")
  for param in query.parameters do
    println("-- #{param.name} = #{param.value}")
  end
  println(String.trim(query.sql))
end

fn read(query :: CompiledSeries) -> Unit!String do
  let reader = ClickHouseLogReader {
    endpoint: Env.get("SERIES_CLICKHOUSE", ""), user: "series_dash", password: ""
  }
  let request = List.reduce(query.parameters, scoped_log_request(reader, query.project_id, 12000, 65536),
    fn req, param -> Http.query(req, param.name, param.value) end)
  let response = Http.send(Http.body(request, query.sql <> "\nFORMAT TabSeparated"))?
  if response.status != 200 || Map.has_key(response.headers, "x-clickhouse-exception-code") do
    return Err("series query failed: #{response.body}")
  end
  println(String.trim(response.body))
  Ok(())
end

fn fixture() -> Unit!String do
  let anchor = Env.get_int("SERIES_ANCHOR_NS", 1795737600000000000)
  let deletions = EventDeletions.ExcludeRecords([require(U64.parse("4"))])
  let mode = Env.get("SERIES_CASE", "")
  if mode == "invalid" do
    reject_invalid(anchor)
    println("invalid queries rejected")
    return Ok(())
  end
  let query = case mode do
    "seven" -> event_query(1, deletions, seven_day(anchor))?
    "example" -> event_query(1, deletions, example(anchor))?
    "tenant2" -> event_query(2, EventDeletions.ExcludeRecords([]), seven_day(anchor))?
    "deleted" -> event_query(1, EventDeletions.ProjectDeleted, example(anchor))?
    "logs" ->
      let input = logs(anchor)
      let original = log_query(input)?
      let reused = log_query(input)?
      if original.sql != reused.sql do
        return Err("reused series formula changed the compiled SQL")
      end
      reused
    _ -> return Err("unknown series fixture case")
  end
  if Env.get("SERIES_CLICKHOUSE", "") == "" do
    print_golden(query)
    Ok(())
  else
    read(query)
  end
end

fn main() do
  require(fixture())
end
