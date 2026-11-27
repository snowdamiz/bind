# LLM metering

The Mesh package `bind-llm-metering` exposes `LlmMetering`. PostgreSQL stores
attempts and serializes budget decisions across workers. Both budget lanes start
with empty limits, so the migration alone leaves dispatch disabled.

## Attempt lifecycle

An attempt is keyed by `(project_id, run_id, turn)`. `run_id` is a UUID shared
by the turns of a run. Each new provider attempt uses a distinct turn number.
A retry after a lost database reply uses the original key and request fields.

- `reserve` takes a positive upper bound in nanoUSD, where 1 USD equals
  1,000,000,000 nanoUSD. The caller covers the maximum charge across allowed
  routes and token limits. Only `Admitted(permit)` authorizes one dispatch.
  The caller checks `can_dispatch` immediately before the request in the same
  process. The window is at most 30 seconds, ends by UTC midnight, and includes
  time spent waiting for the database.
- `AlreadyRecorded`, `DispatchWindowElapsed`, denials, and errors authorize
  zero requests. Budget and breaker denials leave the key available for a
  later admission check. An existing reservation always consumes that key.
- `record_guard_blocked` records one terminal row with zero tokens and zero
  cost. It works while admission is disabled. It shares the attempt key with
  `reserve`, so a recorded guard block also consumes that key.
- `finalize` records the first terminal result and replaces the reserved
  amount with authoritative provider cost when available. An exact replay
  returns `SameFinalization`. A changed replay returns
  `ConflictingFinalization` and preserves the first result. An unknown key
  returns `UnknownAttempt`.

A reservation without a final result becomes uncertain 150 seconds after its
dispatch window closes. The upper bound stays charged to the original UTC day.
A late authoritative result can settle that reservation. A terminal timeout
or provider error with unknown cost also keeps the full reservation and
preserves that result on replay. A missing reply alone gives the caller no
authority to resend or to finalize with zero cost.

## Budget and breaker state

`bind_migrator` owns the controls. Configuration changes use
`llm_lock_meter()` within the same read-committed transaction. The transaction
also sets `bind.project_id` when changing a project's override.

- `llm_controls` sets a UTC daily cap and a default UTC daily project cap for
  each lane. Purposes named `chat` or starting with `chat.` use the chat lane.
  All other purposes use the background lane.
- `llm_project_limits` can override each project's daily cap per lane.
  `llm_purpose_limits` sets a daily cap across projects for each exact purpose.
  An absent effective cap denies admission. A zero cap disables that scope.
- For the `structure` family, a project can reserve 500 fast attempts and
  20 distinct strong runs per UTC day. Continued turns in a strong run
  still use the cost budgets. Monthly new-shape allowances depend on the
  structuring scheduler's shape accounting.
- A 403 or 404 settlement halts both lanes with reason `routing`. A 402
  halts the background lane with reason `credits`. Cost above the reserved
  upper bound records the full cost and halts the affected lane. The persistent
  halt has a reason and timestamp for operators. The owner clears it by setting
  `halt_reason` and `halted_at` to NULL. The `paused` flag controls the manual
  pause independently.
- Background cost above five times the preceding 168-hour hourly mean denies
  new background admissions while that condition holds. Spend-spike detection
  starts once the baseline contains recorded spend. If more than 10 of the most
  recent 20 settled or stale background attempts in `llm_calls` failed, the
  breaker waits 60 seconds and then allows one budget-eligible probe. A successful probe
  resets the sample. A failed or expired probe starts another 60-second wait.

## Admin console read contract

The admin API authorizes a staff session and selects the project before it
opens a read transaction as `bind_api`. The API sets `bind.project_id`
transaction-locally with `set_config('bind.project_id', $1::text, true)`. Forced
row-level security scopes both views to that project. The operations agent
keeps its existing system-only access.

| View | Fields for the console |
| --- | --- |
| `public.llm_daily_usage` | One row per UTC day, project, lane, purpose, and tier. Sum `recorded_cost_nusd` for monthly cost and `call_count` for metered attempts. `guard_blocked_count` and `uncertain_count` count those outcomes separately. |
| `public.llm_call_details` | One row per attempt. Filter by project and a half-open UTC range on `started_at`. Page in descending `(started_at, id)` order. `status` includes `uncertain` for a stale reservation. `cost_uncertain` also covers settled errors with missing cost. |

`cost_nusd` and `cost_usd` contain recorded provider cost and are NULL when
cost is unknown. `budget_cost_nusd` includes reservations. The console can
serialize costs as decimal strings to preserve precision. The detail view
contains call metadata and token counts.

To read monthly cost by tier and purpose, use the same scoped transaction.

```sql
SELECT tier, purpose, sum(call_count) AS call_count,
	sum(recorded_cost_nusd)::text AS cost_nusd
FROM public.llm_daily_usage
WHERE project_id = $1::bigint AND usage_day >= $2::date AND usage_day < $3::date
GROUP BY tier, purpose
ORDER BY tier, purpose;
```

Project deletion removes the project's metering rows. An owner-only table
keeps spend by lane, purpose, and timestamp for budget and spike checks.
Rows older than 169 hours are eligible for operator cleanup.

## Verification

`python3 lib/llm/metering/tests/verify.py` starts an isolated PostgreSQL server
and runs the Mesh package test against it. `MESHC_BIN` selects the pinned Mesh
compiler and `PG_BINDIR` selects the PostgreSQL binaries. The gate exercises
contending sessions, uncertain attempts, breaker state, scoped cost reads,
and migration replay and reversal.
