pub struct ChatReadBudget do
  queries_left :: Int
  rows_left :: Int
  deadline_ns :: Int
end

pub fn fresh_chat_read_budget(deadline_ns :: Int) -> ChatReadBudget do
  ChatReadBudget { queries_left: 6, rows_left: 3_000_000_000, deadline_ns: deadline_ns }
end

## Charge the full engine ceiling before dispatch. On uncertain completion the
## charge stands. Only an observed engine result can refund unused rows.
pub fn charge_chat_reads(budget :: ChatReadBudget,
  queries :: Int,
  rows :: Int) -> ChatReadBudget!String do
  if Monotonic.now_nanos() >= budget.deadline_ns do
    return Err("chat_turn_deadline")
  end
  if queries < 0
    || rows < 0
    || budget.queries_left > 6
    || budget.rows_left > 3_000_000_000
    || queries > budget.queries_left
    || rows > budget.rows_left do
    return Err("chat_query_budget")
  end
  Ok(%{budget | queries_left: budget.queries_left - queries, rows_left: budget.rows_left - rows})
end
