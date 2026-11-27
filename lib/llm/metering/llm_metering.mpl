pub struct LlmAttemptKey do
  project_id :: Int
  run_id :: String
  turn :: Int
end

pub type LlmTier do
  Fast
  Strong
end

pub struct LlmAttempt do
  key :: LlmAttemptKey
  purpose :: String
  tier :: LlmTier
  model :: String
  shapes :: Int
end

pub type LlmDenial do
  MeterUnconfigured
  ProjectProcessingDisabled
  ProjectBudget
  PurposeBudget
  GlobalBudget
  TierBudget
  BreakerOpen
  SpendSpike
end

pub struct LlmPermit do
  dispatch_deadline_ns :: Int
end

pub type LlmAdmission do
  Admitted(LlmPermit)
  DispatchWindowElapsed
  AlreadyRecorded
  Denied(LlmDenial)
end

pub type LlmFinalStatus do
  CallOk
  CallTimeout
  CallInvalidJson
  CallLength
  CallProviderError
end

pub struct LlmFinalCall do
  status :: LlmFinalStatus
  cost_nusd :: Option<Int>
  provider :: Option<String>
  http_status :: Option<Int>
  prompt_tokens :: Int
  cached_tokens :: Int
  completion_tokens :: Int
  reasoning_tokens :: Int
  latency_ms :: Option<Int>
  finish_reason :: Option<String>
end

pub type LlmSettlement do
  Finalized
  SameFinalization
  ConflictingFinalization
  UnknownAttempt
end

fn tier_name(tier :: LlmTier) -> String do
  case tier do
    Fast -> "fast"
    Strong -> "strong"
  end
end

fn final_status_name(status :: LlmFinalStatus) -> String do
  case status do
    CallOk -> "ok"
    CallTimeout -> "timeout"
    CallInvalidJson -> "invalid_json"
    CallLength -> "length"
    CallProviderError -> "provider_error"
  end
end

fn optional_int(value :: Option<Int>) -> String do
  case value do
    Some(number) -> "#{number}"
    None -> ""
  end
end

fn optional_text(value :: Option<String>) -> String do
  case value do
    Some(text) -> text
    None -> ""
  end
end

fn set_scope(conn :: borrow PgConn, key :: LlmAttemptKey) -> Unit!String do
  let _ = Pg.query(conn, "SELECT set_config('bind.project_id', $1, true)", ["#{key.project_id}"])?
  Ok(())
end

fn reserve_in(conn :: borrow PgConn,
  attempt :: LlmAttempt,
  reserved_nusd :: Int) -> Map<String, String>!String do
  set_scope(conn, attempt.key)?
  let key = attempt.key
  let rows = Pg.query(conn,
    "SELECT decision, dispatch_window_ms FROM public.llm_reserve($1::bigint, $2::uuid, "
      <> "$3::integer, $4, $5, $6, $7::integer, $8::bigint)",
    [
      "#{key.project_id}",
      key.run_id,
      "#{key.turn}",
      attempt.purpose,
      tier_name(attempt.tier),
      attempt.model,
      "#{attempt.shapes}",
      "#{reserved_nusd}"
    ])?
  case rows do
    [row] -> Ok(row)
    _ -> Err("LLM reserve returned an unexpected row count")
  end
end

## Return an admission only after the reservation commits. Dispatch once and before the deadline.
pub fn reserve(pool :: PoolHandle,
  attempt :: LlmAttempt,
  reserved_nusd :: Int) -> LlmAdmission!String do
  if reserved_nusd <= 0 do
    return Err("LLM reservation requires a positive nanoUSD upper bound")
  end
  let started_ns = Monotonic.now_nanos()
  let row = Repo.transaction(pool,
    fn(conn :: borrow PgConn) -> reserve_in(conn, attempt, reserved_nusd) end)?
  case Map.get(row, "decision") do
    "admitted" ->
      case String.to_int(Map.get(row, "dispatch_window_ms")) do
        Some(window_ms) ->
          let permit = LlmPermit { dispatch_deadline_ns: started_ns + window_ms * 1_000_000 }
          if can_dispatch(permit) do
            Ok(Admitted(permit))
          else
            Ok(DispatchWindowElapsed)
          end
        None -> Err("LLM reserve returned an invalid dispatch window")
      end
    "duplicate" -> Ok(AlreadyRecorded)
    "unconfigured" -> Ok(Denied(MeterUnconfigured))
    "project_processing_disabled" -> Ok(Denied(ProjectProcessingDisabled))
    "project_budget" -> Ok(Denied(ProjectBudget))
    "purpose_budget" -> Ok(Denied(PurposeBudget))
    "global_budget" -> Ok(Denied(GlobalBudget))
    "tier_budget" -> Ok(Denied(TierBudget))
    "breaker_open" -> Ok(Denied(BreakerOpen))
    "spend_spike" -> Ok(Denied(SpendSpike))
    _ -> Err("LLM reserve returned an unknown decision")
  end
end

## Check immediately before the outbound request, in the process that obtained the permit.
pub fn can_dispatch(permit :: LlmPermit) -> Bool do
  Monotonic.now_nanos() < permit.dispatch_deadline_ns
end

## Record a guard rejection idempotently. It carries zero tokens and zero cost.
pub fn record_guard_blocked(pool :: PoolHandle, attempt :: LlmAttempt) -> Unit!String do
  let row = Repo.transaction(pool, fn(conn :: borrow PgConn) -> reserve_in(conn, attempt, 0) end)?
  case Map.get(row, "decision") do
    "guard_blocked" -> Ok(())
    "duplicate" -> Ok(())
    _ -> Err("LLM guard record returned an unknown decision")
  end
end

fn finalize_in(conn :: borrow PgConn,
  key :: LlmAttemptKey,
  result :: LlmFinalCall) -> LlmSettlement!String do
  set_scope(conn, key)?
  let sql = "SELECT public.llm_finalize($1::bigint, $2::uuid, $3::integer, $4, nullif($5,'')::bigint, "
    <> "nullif($6,''), nullif($7,'')::integer, $8::integer, $9::integer, $10::integer, "
    <> "$11::integer, nullif($12,'')::integer, nullif($13,'')) AS settlement"
  let rows = Pg.query(conn,
    sql,
    [
      "#{key.project_id}",
      key.run_id,
      "#{key.turn}",
      final_status_name(result.status),
      optional_int(result.cost_nusd),
      optional_text(result.provider),
      optional_int(result.http_status),
      "#{result.prompt_tokens}",
      "#{result.cached_tokens}",
      "#{result.completion_tokens}",
      "#{result.reasoning_tokens}",
      optional_int(result.latency_ms),
      optional_text(result.finish_reason)
    ])?
  case rows do
    [row] ->
      case Map.get(row, "settlement") do
        "finalized" -> Ok(Finalized)
        "duplicate" -> Ok(SameFinalization)
        "conflict" -> Ok(ConflictingFinalization)
        "unknown_attempt" -> Ok(UnknownAttempt)
        _ -> Err("LLM finalize returned an unknown settlement")
      end
    _ -> Err("LLM finalize returned an unexpected row count")
  end
end

pub fn finalize(pool :: PoolHandle,
  key :: LlmAttemptKey,
  result :: LlmFinalCall) -> LlmSettlement!String do
  Repo.transaction(pool, fn(conn :: borrow PgConn) -> finalize_in(conn, key, result) end)
end
