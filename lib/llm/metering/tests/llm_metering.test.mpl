from LlmMetering import (
  LlmAttemptKey,
  LlmAttempt,
  LlmTier,
  LlmPermit,
  LlmAdmission,
  LlmDenial,
  LlmFinalCall,
  LlmFinalStatus,
  LlmSettlement,
  reserve,
  can_dispatch,
  record_guard_blocked,
  finalize
)

fn exercise(pool :: PoolHandle) -> Unit!String do
  let key = LlmAttemptKey { project_id: 5, run_id: "00000000-0000-0000-0000-000000000501", turn: 0 }
  let attempt = LlmAttempt {
    key: key,
    purpose: "structure.enrich",
    tier: Fast,
    model: "fixture/model",
    shapes: 8
  }
  assert(case reserve(pool, attempt, 0) do
    Err(_) -> true
    _ -> false
  end)
  case reserve(pool, attempt, 10)? do
    Admitted(permit) -> assert(can_dispatch(permit))
    _ -> return Err("first reservation must admit the fixture")
  end
  assert(!can_dispatch(LlmPermit { dispatch_deadline_ns: 0 }))
  assert(case reserve(pool, attempt, 10)? do
    AlreadyRecorded -> true
    _ -> false
  end)
  let next_key = LlmAttemptKey { project_id: 5, run_id: key.run_id, turn: 1 }
  let next = LlmAttempt {
    key: next_key,
    purpose: attempt.purpose,
    tier: attempt.tier,
    model: attempt.model,
    shapes: 1
  }
  assert(case reserve(pool, next, 1)? do
    Denied(ProjectBudget) -> true
    _ -> false
  end)
  let usage = LlmFinalCall {
    status: CallOk,
    cost_nusd: Some(3),
    provider: Some("fixture/us"),
    http_status: Some(200),
    prompt_tokens: 100,
    cached_tokens: 20,
    completion_tokens: 40,
    reasoning_tokens: 10,
    latency_ms: Some(80),
    finish_reason: Some("stop")
  }
  assert(case finalize(pool, next_key, usage)? do
    UnknownAttempt -> true
    _ -> false
  end)
  assert(case finalize(pool, key, usage)? do
    Finalized -> true
    _ -> false
  end)
  assert(case finalize(pool, key, usage)? do
    SameFinalization -> true
    _ -> false
  end)
  let interrupted = LlmFinalCall {
    status: CallTimeout,
    cost_nusd: None,
    provider: None,
    http_status: None,
    prompt_tokens: 0,
    cached_tokens: 0,
    completion_tokens: 0,
    reasoning_tokens: 0,
    latency_ms: None,
    finish_reason: None
  }
  assert(case finalize(pool, key, interrupted)? do
    ConflictingFinalization -> true
    _ -> false
  end)
  case reserve(pool, next, 7)? do
    Admitted(permit) -> assert(can_dispatch(permit))
    _ -> return Err("settlement must release the unused reservation")
  end
  assert(case finalize(pool, next_key, interrupted)? do
    Finalized -> true
    _ -> false
  end)
  assert(case finalize(pool, next_key, interrupted)? do
    SameFinalization -> true
    _ -> false
  end)
  let blocked_key = LlmAttemptKey { project_id: 5, run_id: key.run_id, turn: 2 }
  let blocked = LlmAttempt {
    key: blocked_key,
    purpose: attempt.purpose,
    tier: attempt.tier,
    model: attempt.model,
    shapes: 1
  }
  record_guard_blocked(pool, blocked)?
  record_guard_blocked(pool, blocked)?
  assert(case reserve(pool, blocked, 1) do
    Err(_) -> true
    _ -> false
  end)
  Ok(())
end

fn run() -> Unit!String do
  let pool = Pool.open(Env.get("BIND_LLM_TEST_DATABASE_URL", ""), 1, 1, 1000)?
  let result = exercise(pool)
  Pool.close(pool)
  result
end

test("Mesh metering commits once and preserves unused and uncertain cost correctly") do
  case run() do
    Ok(()) -> assert(true)
    Err(error) -> panic(error)
  end
end
