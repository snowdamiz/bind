from ChatToolScope import ChatToolScope

pub struct RunQueryFailure do
  code :: String
  path :: String
  message :: String
end

pub struct RunQueryBudget do
  queries_left :: Int
  scan_rows_left :: Int
  deadline_ns :: Int
end

pub struct RunQueryReservation do
  scope :: ChatToolScope
  deadline_ns :: Int
end

pub fn run_query_failure(code :: String, path :: String, message :: String) -> RunQueryFailure do
  RunQueryFailure { code: code, path: path, message: message }
end

pub fn query_timeout() -> RunQueryFailure do
  run_query_failure("query_timeout", "arguments", "Narrow the time range and try again.")
end

pub fn query_unavailable() -> RunQueryFailure do
  run_query_failure("query_unavailable", "arguments", "The scoped query could not be completed.")
end

pub fn query_limited() -> RunQueryFailure do
  run_query_failure("query_result_limit", "arguments", "Return fewer rows or columns and try again.")
end

pub fn run_query_scan_reservation() -> Int = 1_000_000_000

## The turn owner replaces its balance before starting each worker. A successful
## read can return unused scan capacity. Failed reads retain the full reservation.
pub fn reserve_run_query(scope :: ChatToolScope, budget :: RunQueryBudget) -> (RunQueryBudget, RunQueryReservation)!RunQueryFailure do
  let rows = run_query_scan_reservation()
  if budget.queries_left < 1 || budget.queries_left > 6
    || budget.scan_rows_left < rows || budget.scan_rows_left > 3 * rows do
    return Err(run_query_failure("query_budget_exhausted", "arguments", "The turn has exhausted its query budget."))
  end
  if budget.deadline_ns <= Monotonic.now_nanos() do
    return Err(query_timeout())
  end
  let remaining = %{budget | queries_left: budget.queries_left - 1, scan_rows_left: budget.scan_rows_left - rows}
  Ok((remaining, RunQueryReservation { scope: scope, deadline_ns: budget.deadline_ns }))
end

pub fn query_scope_denied(_ :: String) -> RunQueryFailure do
  run_query_failure("query_scope_denied", "arguments", "The chat read scope is unavailable.")
end
