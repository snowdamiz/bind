from AlertTypes import (
  ChangeOffset,
  Comparison,
  Direction,
  MetricCondition,
  MetricRule,
  NoDataPolicy
)
from QueryTime import duration_ns

pub struct MetricRuleSource do
  rule :: MetricRule
  every_ns :: Int
  measure :: Option<String>
  query :: Option<Json>
end

fn text(value :: Json, key :: String) -> String!String do
  Json.as_string(Json.object_get(value, key)?)
end

fn number(value :: Json, key :: String) -> Float!String do
  let token = Json.encode(Json.object_get(value, key)?)
  case String.to_float(token) do
    Some(value) when value >= -1.7976931348623157e308
      && value <= 1.7976931348623157e308 -> Ok(value)
    _ -> Err("invalid alert number")
  end
end

fn duration(value :: Json, key :: String, allow_zero :: Bool) -> Int!String do
  let token = text(value, key)?
  if allow_zero && token == "0s" do
    Ok(0)
  else
    duration_ns(token)
  end
end

fn direction(value :: Json) -> Direction!String do
  case text(value, "direction")? do
    "up" -> Ok(Direction.Up)
    "down" -> Ok(Direction.Down)
    "either" -> Ok(Direction.Either)
    _ -> Err("invalid alert direction")
  end
end

fn comparison(value :: Json) -> Comparison!String do
  case text(value, "op")? do
    "gt" -> Ok(Comparison.Greater)
    "gte" -> Ok(Comparison.AtLeast)
    "lt" -> Ok(Comparison.Less)
    "lte" -> Ok(Comparison.AtMost)
    _ -> Err("invalid alert comparator")
  end
end

fn offset(value :: Json) -> ChangeOffset!String do
  case text(value, "offset")? do
    "window" -> Ok(ChangeOffset.Window)
    "1d" -> Ok(ChangeOffset.Day)
    "7d" -> Ok(ChangeOffset.Week)
    _ -> Err("invalid alert offset")
  end
end

fn quota_thresholds(spec :: Json) -> List<Int>!String do
  let values = Json.object_get(spec, "thresholds")?
  let length = Json.array_length(values)?
  if length < 1 || length > 100 do
    return Err("invalid quota threshold count")
  end
  let thresholds = for index in 0..length do
    let value = Json.as_int(Json.array_get(values, index)?)?
    if value < 1 || value > 100 do
      return Err("invalid quota threshold")
    end
    value
  end
  Ok(thresholds)
end

fn decode_condition(spec :: Json, kind :: String) -> MetricCondition!String do
  case kind do
    "threshold" ->
      let condition = Json.object_get(spec, "condition")?
      Ok(MetricCondition.Threshold(comparison(condition)?,
        number(condition, "value")?,
        number(condition, "resolve_value")?))
    "change" -> Ok(MetricCondition.Change(offset(spec)?,
      direction(spec)?,
      number(spec, "pct")?,
      number(spec, "min_delta")?))
    "anomaly" -> Ok(MetricCondition.Anomaly(direction(spec)?,
      number(spec, "k")?,
      number(spec, "min_delta")?))
    "absence" -> Ok(MetricCondition.Absence(duration(spec, "lookback", false)?))
    "ingestion_stopped" -> Ok(MetricCondition.IngestionStopped)
    "quota" -> Ok(MetricCondition.Quota(quota_thresholds(spec)?))
    _ -> Err("rule is not a scheduled metric rule")
  end
end

## Read only canonical, server-validated rule documents from the immutable rule versions.
pub fn decode_metric_rule(raw :: String) -> MetricRuleSource!String do
  let spec = Json.parse(raw)?
  if Json.as_int(Json.object_get(spec, "spec_version")?)? != 1 do
    return Err("unsupported alert spec version")
  end
  let kind = text(spec, "type")?
  let condition = decode_condition(spec, kind)?
  let no_data = case text(spec, "no_data")? do
    "keep" -> NoDataPolicy.Keep
    "ok" -> NoDataPolicy.Recover
    _ -> return Err("invalid alert no-data policy")
  end
  let query = if kind == "quota" do
    None
  else
    Some(Json.object_get(spec, "query")?)
  end
  let measure = case kind do
    "quota" -> None
    "ingestion_stopped" -> Some("log_count")
    _ -> Some(text(Json.object_get(spec, "condition")?, "measure")?)
  end
  Ok(MetricRuleSource {
    rule: MetricRule {
      condition: condition,
      window_ns: duration(spec, "window", false)?,
      delay_ns: duration(spec, "delay", true)?,
      hold_ns: duration(spec, "for", true)?,
      resolve_after_ns: duration(spec, "resolve_after", true)?,
      no_data: no_data
    },
    every_ns: duration(spec, "every", false)?,
    measure: measure,
    query: query
  })
end
