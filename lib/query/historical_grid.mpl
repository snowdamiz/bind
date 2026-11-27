from QueryRelation import QueryParameter, ScopedRelation

pub struct HistoricalGrid do
  first_horizon_ns :: Int
  cadence_ns :: Int
  window_ns :: Int
  window_count :: Int
  comparison_offset_ns :: Option<Int>
end

fn bind(name :: String, value :: Int) -> QueryParameter do
  QueryParameter { name: "param_history_#{name}", value: "#{value}" }
end

## A source timestamp t (shifted by the comparison offset for the prior side)
## belongs to each grid horizon h satisfying t < h <= t + window.
pub fn expand_history(relation :: ScopedRelation, grid :: HistoricalGrid) -> ScopedRelation do
  let (periods, shift, bindings) = case grid.comparison_offset_ns do
    None -> ("[toUInt8(0)]", "0", [])
    Some(offset) -> ("[toUInt8(0), toUInt8(1)]",
      "if(history_period = 1, {history_offset:Int64}, 0)",
      [bind("offset", offset)])
  end
  # Work relative to the first horizon so adding the width cannot overflow
  # when the source timestamp is close to the end of Int64 nanoseconds.
  let sql = """
SELECT *, arrayJoin(range(toUInt64(history_lo), toUInt64(greatest(history_lo, history_end)))) AS history_slot
FROM (
  SELECT *,
    if(history_relative < 0, 0, intDiv(history_relative, {history_step:Int64}) + 1) AS history_lo,
    if(history_relative < -{history_width:Int64}, 0,
      least({history_count:Int64}, intDiv(history_relative + {history_width:Int64}, {history_step:Int64}) + 1)) AS history_end
  FROM (
    SELECT *, arrayJoin(#{periods}) AS history_period,
      toUnixTimestamp64Nano(ts) - {history_first:Int64} + #{shift} AS history_relative
    FROM (#{relation.sql}) AS history_source
  )
)
"""
  %{relation |
    sql: sql,
    parameters: relation.parameters
      ++ bindings
      ++ [
        bind("first", grid.first_horizon_ns),
        bind("step", grid.cadence_ns),
        bind("count", grid.window_count),
        bind("width", grid.window_ns)
      ]
  }
end

## Each compiler emits one row per instance, period and occupied slot with
## columns history_key, history_slot, history_period and history_value.
pub fn pack_history(relation :: ScopedRelation, max_instances :: Int) -> ScopedRelation do
  let sentinel = max_instances + 1
  let sql = """
SELECT groupArray(#{sentinel})((history_key, history_cells)) AS history
FROM (
  SELECT history_key, groupArray((history_slot, history_period, history_value)) AS history_cells
  FROM (#{relation.sql}) AS history_values
  GROUP BY history_key
  LIMIT #{sentinel}
)
"""
  %{relation | sql: sql}
end
