from QueryRelation import QueryWindow
from Kinds.Scalar.Expressions import (
  ScalarAggregate,
  ScalarColumn,
  ScalarComparison,
  ScalarFilter,
  ScalarFormulaTerm,
  ScalarValue
)
from Kinds.Scalar.Scalar import compile_scalar
from FixtureCases import aggregate, event_query, event_scope, formula, log_query, log_scope, require

test("scalar previous period SQL and typed bindings match the golden statement") do
  let statement = require(compile_scalar(log_scope(1, 3000000001), log_query()))
  let expected = """
SELECT toString(a0) AS m0,
  toString(a1) AS m1,
  toString(ifNotFinite(divideOrNull(toFloat64(a1), toFloat64(a0)), NULL)) AS m2,
  toString(pa0) AS pm0,
  toString(pa1) AS pm1,
  toString(ifNotFinite(divideOrNull(toFloat64(pa1), toFloat64(pa0)), NULL)) AS pm2
FROM (
  SELECT countIf(ts >= fromUnixTimestamp64Nano({scalar_split_ns:Int64}, 'UTC') AND 1) AS a0,
  countIf(ts < fromUnixTimestamp64Nano({scalar_split_ns:Int64}, 'UTC') AND 1) AS pa0,
  countIf(ts >= fromUnixTimestamp64Nano({scalar_split_ns:Int64}, 'UTC') AND severity >= {scalar_local1_0:UInt8}) AS a1,
  countIf(ts < fromUnixTimestamp64Nano({scalar_split_ns:Int64}, 'UTC') AND severity >= {scalar_local1_0:UInt8}) AS pa1
  FROM (SELECT ts, rec_seq, event_id, template_id, env, service, release, severity, body
FROM bind.logs
WHERE project_id = 1 AND rec_seq NOT IN (74)
  AND ts >= fromUnixTimestamp64Nano({read_from:Int64}, 'UTC')
  AND ts < fromUnixTimestamp64Nano({read_until:Int64}, 'UTC')) AS scoped
  WHERE env = unhex({scalar_filter0:String})
) AS measures
FORMAT JSONCompactEachRow
"""
  assert_eq(statement.sql, expected)
  assert_eq(statement.project_id, 1)
  assert_eq(List.map(statement.parameters, fn binding -> (binding.name, binding.value) end),
    [
      ("param_read_from", "1000000001"),
      ("param_read_until", "5000000001"),
      ("param_scalar_split_ns", "3000000001"),
      ("param_scalar_filter0", "6465706c6f79275c090ae99baa"),
      ("param_scalar_local1_0", "17")
    ])
end

test("scalar fields come from authorized era bindings and names never become SQL") do
  let query = log_query()
  let amount = ScalarColumn.Field("fld_amount")
  let measures = [
    aggregate("unsafe') name",
      ScalarAggregate.Sum,
      Some(amount),
      [ScalarFilter.Compare(amount, ScalarComparison.Gt, ScalarValue.IntegerValue(18))]),
    formula("derived",
      [
        ScalarFormulaTerm.Reference("unsafe') name"),
        ScalarFormulaTerm.Constant(1.5),
        ScalarFormulaTerm.Add
      ])
  ]
  let statement = require(compile_scalar(event_scope(1, 3000000001),
    %{query | measures: measures, filters: []}))
  let expected = """
SELECT toString(a0) AS m0,
  toString(ifNotFinite((toFloat64(a0) + {scalar_m1_127:Float64}), NULL)) AS m1,
  toString(pa0) AS pm0,
  toString(ifNotFinite((toFloat64(pa0) + {scalar_pm1_127:Float64}), NULL)) AS pm1
FROM (
  SELECT sumOrNullIf(toInt128(f0), ts >= fromUnixTimestamp64Nano({scalar_split_ns:Int64}, 'UTC') AND f0 > {scalar_local0_0:Int64}) AS a0,
  sumOrNullIf(toInt128(f0), ts < fromUnixTimestamp64Nano({scalar_split_ns:Int64}, 'UTC') AND f0 > {scalar_local0_0:Int64}) AS pa0
  FROM (SELECT ts, rec_seq, event_id, template_id, env, service, release, severity, actor, account, if(event_id = 9007199254741027, multiIf(template_id = 9223372036854775807 AND parser_version = 1, i01, template_id = 9223372036854775807 AND parser_version = 2, toInt64OrNull(if(mapContains(extra, unhex('666c645f616d6f756e74')), extra[unhex('666c645f616d6f756e74')], NULL)), CAST(NULL AS Nullable(Int64))), CAST(NULL AS Nullable(Int64))) AS f0
FROM bind.events
WHERE (project_id = 1 AND rec_seq NOT IN (74) AND gen NOT IN (7) AND (gen = 0 OR (edge = 0 AND (template_id, parser_version, gen, rec_seq) IN ((9223372036854775807,2,3,18446744073709551615)))) AND (edge != 0 OR (template_id, parser_version, gen, rec_seq) NOT IN ((9223372036854775807,1,0,18446744073709551615)))) AND event_id IN (9007199254741027)
  AND ts >= fromUnixTimestamp64Milli({read_from:Int64}, 'UTC')
  AND ts < fromUnixTimestamp64Milli({read_until:Int64}, 'UTC')) AS scoped
  WHERE 1
) AS measures
FORMAT JSONCompactEachRow
"""
  assert_eq(statement.sql, expected)
  assert_eq(List.map(statement.parameters, fn binding -> (binding.name, binding.value) end),
    [
      ("param_read_from", "1001"),
      ("param_read_until", "5001"),
      ("param_scalar_split_ns", "3000000001"),
      ("param_scalar_local0_0", "18"),
      ("param_scalar_m1_127", "1.5"),
      ("param_scalar_pm1_127", "1.5")
    ])
  assert(!String.contains(statement.sql, "unsafe') name"))
end

fn rejected<T>(value :: T!String, message :: String) do
  case value do
    Ok(_) -> panic("scalar accepted invalid input")
    Err(error) -> assert_eq(error, message)
  end
end

test("scalar rejects mismatched columns, names, formulas and comparison windows") do
  let scope = event_scope(1, 3000000001)
  let query = log_query()
  let amount = ScalarColumn.Field("fld_amount")
  rejected(compile_scalar(scope,
      %{query |
        measures: [
          aggregate("x", ScalarAggregate.Count, Some(ScalarColumn.Field("fld_unknown")), [])
        ]
      }),
    "scalar field is outside the authorized relation")
  rejected(compile_scalar(scope,
      %{query |
        filters: [ScalarFilter.Compare(amount, ScalarComparison.Eq, ScalarValue.TextValue("18"))]
      }),
    "scalar filter value does not match its column type")
  rejected(compile_scalar(scope,
      %{query | measures: [aggregate("x", ScalarAggregate.Sum, Some(ScalarColumn.Env), [])]}),
    "scalar numerical aggregate requires a numeric column")
  rejected(compile_scalar(scope,
      %{query |
        measures: [
          formula("x", [ScalarFormulaTerm.Constant(1.0)]),
          formula("x", [ScalarFormulaTerm.Constant(2.0)])
        ]
      }),
    "scalar measure names must be unique")
  rejected(compile_scalar(scope,
      %{query | measures: [formula("x", [ScalarFormulaTerm.Reference("missing")])]}),
    "scalar formula references an unknown measure")
  rejected(compile_scalar(scope,
      %{query |
        measures: [formula("x", [ScalarFormulaTerm.Constant(1.0), ScalarFormulaTerm.Divide])]
      }),
    "scalar formula operator requires two operands")
  rejected(compile_scalar(scope,
      %{query |
        measures: [
          formula("x", [ScalarFormulaTerm.Reference("y")]),
          formula("y", [ScalarFormulaTerm.Reference("x")])
        ]
      }),
    "scalar formula is cyclic or exceeds 128 expanded terms")
  rejected(compile_scalar(%{scope |
        window: QueryWindow { from_ns: -9223372036854775807, until_ns: -9223372036854775805 }
      },
      query),
    "scalar previous period starts outside Int64 nanoseconds")
  rejected(compile_scalar(%{scope |
        window: QueryWindow { from_ns: -9000000000000000000, until_ns: 9000000000000000000 }
      },
      query),
    "scalar query duration exceeds Int64 nanoseconds")
end

test("one typed scalar query can be compiled repeatedly across scopes") do
  let query = event_query()
  let first = require(compile_scalar(event_scope(1, 3000000001), query))
  let second = require(compile_scalar(event_scope(2, 3000000001), query))
  assert_eq(first.project_id, 1)
  assert_eq(second.project_id, 2)
end
