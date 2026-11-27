from EventVisibility import EventDeletionJournal
from QueryRelation import (
  QueryParameter,
  QueryWindow,
  ReadFieldType,
  RelationSource,
  ResolvedReadField,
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

pub fn compile_distribution(project_id :: Int,
  window :: QueryWindow,
  source :: RelationSource,
  journal :: EventDeletionJournal,
  field :: ResolvedReadField,
  options :: DistributionOptions) -> CompiledDistribution!String do
  case field.field_type do
    ReadFieldType.IntegerField -> ()
    ReadFieldType.FloatField -> ()
    _ -> return Err("distribution requires an integer or float registry field")
  end
  if options.buckets < 1 || options.buckets > 128 do
    return Err("distribution requires 1 to 128 histogram buckets")
  end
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
  let relation = compile_relation(project_id, window, source, journal, [field])?
  let quantiles = if quantile_count == 0 do
    "CAST([], 'Array(Float64)')"
  else
    let levels = for index in 0..quantile_count do
      "{distribution_q#{index}:UInt16} / 10000"
    end
    "if(sample_count = 0, [], quantiles(#{String.join(levels, ", ")})(sample))"
  end
  let sql = """
SELECT
  count() AS row_count,
  count(sample) AS sample_count,
  row_count - sample_count AS missing_count,
  if(sample_count = 0, [], histogram({distribution_buckets:UInt64})(sample)) AS histogram,
  #{quantiles} AS quantiles
FROM (
  SELECT if(isFinite(f0), f0, NULL) AS sample
  FROM (
#{relation.sql}
  )
)
"""
  let buckets = QueryParameter { name: "param_distribution_buckets", value: "#{options.buckets}" }
  Ok(CompiledDistribution {
    project_id: relation.project_id,
    sql: sql,
    parameters: relation.parameters ++ [buckets] ++ quantile_parameters
  })
end
