from EventVisibility import EventDeletions
from Logs import ClickHouseLogReader
from Kinds.Scalar.Expressions import ScalarFormulaTerm
from Kinds.Scalar.Scalar import ScalarCell, ScalarComparisonPeriod, read_scalar
from FixtureCases import (
  event_query,
  event_scope,
  formula,
  journal,
  log_query,
  log_scope,
  require,
  typed_query,
  typed_scope
)

fn show(cells :: List<ScalarCell>) -> String do
  String.join(List.map(cells,
      fn cell -> case cell.value do
        None -> "null"
        Some(value) -> value
      end end),
    "|")
end

fn print_row(label :: String, reader :: ClickHouseLogReader, scope, query) do
  let row = require(read_scalar(reader, scope, query))
  let previous = case row.previous do
    None -> "-"
    Some(cells) -> show(cells)
  end
  println("#{label} #{show(row.current)} / #{previous}")
end

fn main() do
  let split = Env.get_int("SCALAR_SPLIT_NS", 0)
  let reader = ClickHouseLogReader {
    endpoint: Env.get("SCALAR_CLICKHOUSE", ""),
    user: "fixture_dash",
    password: ""
  }
  let events = event_scope(1, split)
  let query = event_query()
  print_row("events", reader, events, query)
  print_row("tenant2", reader, event_scope(2, split), query)
  print_row("deleted",
    reader,
    %{events | journal: journal(1, EventDeletions.ProjectDeleted)},
    query)
  print_row("logs", reader, log_scope(1, split), log_query())
  print_row("typed", reader, typed_scope(split), typed_query())
  let constants = %{query |
    measures: [formula("constant", [ScalarFormulaTerm.Constant(7.0)])],
    comparison: ScalarComparisonPeriod.CurrentOnly
  }
  print_row("constant-empty",
    reader,
    %{events | journal: journal(1, EventDeletions.ProjectDeleted)},
    constants)
end
