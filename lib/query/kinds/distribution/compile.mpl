from EventVisibility import EventDeletionJournal
from Kinds.Breakdown.Compiler import BreakdownFilter, compile_event_filters
from QueryRelation import (
  QueryParameter,
  QueryWindow,
  ReadFieldType,
  RelationSource,
  ResolvedReadField,
  ScopedRelation,
  compile_relation
)

pub struct DistributionOptions do
  buckets :: Int
  quantile_bps :: List<Int>
end

pub struct CompiledDistribution do
  project_id :: Int
  sql :: String
  parameters :: List<QueryParameter>
end

fn numeric_field(field :: ResolvedReadField) -> Unit!String do
  case field.field_type do
    ReadFieldType.IntegerField -> Ok(())
    ReadFieldType.FloatField -> Ok(())
    _ -> Err("distribution requires an integer or float registry field")
  end
end

fn distribution_parameters(options :: DistributionOptions) -> List<QueryParameter>!String do
  let quantile_count = List.length(options.quantile_bps)
  if quantile_count > 16 do
    return Err("distribution supports up to 16 quantiles")
  end
  if Set.size(Set.from_list(options.quantile_bps)) != quantile_count do
    return Err("distribution quantiles must be distinct")
  end
  let quantile_parameters = for (index, level) in List.enumerate(options.quantile_bps) do
    if level < 0 || level > 10000 do
      return Err("distribution quantiles require 0 to 10000 basis points")
    end
    QueryParameter { name: "param_distribution_q#{index}", value: "#{level}" }
  end
  Ok([QueryParameter { name: "param_distribution_buckets", value: "#{options.buckets}" }]
    ++ quantile_parameters)
end

fn distribution_columns(quantile_count :: Int) -> String do
  let quantiles = if quantile_count == 0 do
    "CAST([], 'Array(Float64)')"
  else
    let levels = for index in 0..quantile_count do
      "{distribution_q#{index}:UInt16} / 10000"
    end
    "if(sample_count = 0, [], quantiles(#{String.join(levels, ", ")})(sample))"
  end
  """
  count() AS row_count,
  count(sample) AS sample_count,
  row_count - sample_count AS missing_count,
  if(sample_count = 0, [], histogram({distribution_buckets:UInt64})(sample)) AS histogram,
  #{quantiles} AS quantiles
"""
end

pub fn compile_distribution(project_id :: Int,
  window :: QueryWindow,
  source :: RelationSource,
  journal :: EventDeletionJournal,
  field :: ResolvedReadField,
  options :: DistributionOptions) -> CompiledDistribution!String do
  let _ = numeric_field(field)?
  if options.buckets < 1 || options.buckets > 128 do
    return Err("distribution requires 1 to 128 histogram buckets")
  end
  let parameters = distribution_parameters(options)?
  let relation = compile_relation(project_id, window, source, journal, [field])?
  let columns = distribution_columns(List.length(options.quantile_bps))
  let sql = """
SELECT
#{columns}
FROM (
  SELECT if(isFinite(f0), f0, NULL) AS sample
  FROM (
#{relation.sql}
  )
)
"""
  Ok(CompiledDistribution {
    project_id: relation.project_id,
    sql: sql,
    parameters: relation.parameters ++ parameters
  })
end

pub struct DistributionQuerySpec do
  field_id :: String
  options :: DistributionOptions
  filters :: List<BreakdownFilter>
  compare_previous :: Bool
end

pub fn compile_distribution_query(project_id :: Int,
  window :: QueryWindow,
  source :: RelationSource,
  journal :: EventDeletionJournal,
  fields :: List<ResolvedReadField>,
  spec :: DistributionQuerySpec) -> (ScopedRelation, Int)!String do
  if spec.options.buckets < 2 || spec.options.buckets > 200 do
    return Err("Distribution bucket count must be between 2 and 200.")
  end
  let (index, field) = Option.ok_or(List.find(List.enumerate(fields),
      fn((_, field)) -> field.field_id == spec.field_id end),
    "Distribution requires an approved registry field.")?
  let _ = numeric_field(field)?
  let parameters = distribution_parameters(spec.options)?
  let (clause, filter_params) = compile_event_filters(spec.filters, fields, "distribution_filter")?
  let from_ns = if spec.compare_previous do
    let minimum = -9_223_372_036_854_775_808
    let maximum = 9_223_372_036_854_775_807
    if window.from_ns >= window.until_ns
      || (window.from_ns < 0 && window.until_ns > maximum + window.from_ns) do
      return Err("Distribution comparison requires an in-range time span.")
    end
    let span = window.until_ns - window.from_ns
    if window.from_ns < minimum + span do
      return Err("Distribution previous period starts outside Int64 nanoseconds.")
    end
    window.from_ns - span
  else
    window.from_ns
  end
  let relation = compile_relation(project_id,
    %{window | from_ns: from_ns},
    source,
    journal,
    fields)?
  let columns = distribution_columns(List.length(spec.options.quantile_bps))
  let period = if spec.compare_previous do
    "toUInt8(ts < fromUnixTimestamp64Nano({distribution_split:Int64}, 'UTC'))"
  else
    "toUInt8(0)"
  end
  let split = if spec.compare_previous do
    [QueryParameter { name: "param_distribution_split", value: "#{window.from_ns}" }]
  else
    []
  end
  let sql = """
SELECT period,
#{columns}
FROM (
  SELECT #{period} AS period, if(isFinite(f#{index}), f#{index}, NULL) AS sample
  FROM (
#{relation.sql}
  )
  #{clause}
)
GROUP BY period
ORDER BY period
"""
  Ok((%{relation |
      sql: sql,
      parameters: relation.parameters ++ filter_params ++ parameters ++ split
    },
    from_ns))
end
