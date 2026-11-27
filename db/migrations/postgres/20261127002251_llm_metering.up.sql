CREATE TABLE public.llm_calls (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    project_id bigint NOT NULL REFERENCES public.projects (id) ON DELETE CASCADE,
    run_id uuid NOT NULL,
    turn integer NOT NULL CHECK (turn >= 0),
    purpose text NOT NULL CHECK (purpose COLLATE "C" ~ '^[a-z][a-z0-9_]*(\.[a-z][a-z0-9_]*)*$'
        AND length(purpose) <= 80),
    lane text GENERATED ALWAYS AS (
        CASE WHEN split_part(purpose, '.', 1) = 'chat' THEN 'chat' ELSE 'background' END
    ) STORED,
    tier text NOT NULL CHECK (tier IN ('fast', 'strong')),
    model text NOT NULL CHECK (model COLLATE "C" ~ '^[a-zA-Z0-9_./:@-]{1,160}$'),
    shapes integer NOT NULL CHECK (shapes >= 0),
    started_at timestamptz NOT NULL,
    dispatch_before timestamptz,
    uncertain_after timestamptz,
    finalized_at timestamptz,
    status text NOT NULL CHECK (status IN (
        'reserved', 'ok', 'timeout', 'guard_blocked', 'invalid_json', 'length', 'provider_error'
    )),
    reserved_nusd bigint NOT NULL CHECK (reserved_nusd >= 0),
    cost_nusd bigint CHECK (cost_nusd >= 0),
    cost_usd numeric GENERATED ALWAYS AS (cost_nusd * 0.000000001) STORED,
    budget_cost_nusd bigint GENERATED ALWAYS AS (coalesce(cost_nusd, reserved_nusd)) STORED,
    provider text CHECK (provider COLLATE "C" ~ '^[a-zA-Z0-9_./:@-]{1,160}$'),
    http_status integer CHECK (http_status BETWEEN 100 AND 599),
    prompt_tokens integer NOT NULL DEFAULT 0 CHECK (prompt_tokens >= 0),
    cached_tokens integer NOT NULL DEFAULT 0 CHECK (cached_tokens BETWEEN 0 AND prompt_tokens),
    completion_tokens integer NOT NULL DEFAULT 0 CHECK (completion_tokens >= 0),
    reasoning_tokens integer NOT NULL DEFAULT 0 CHECK (reasoning_tokens BETWEEN 0 AND completion_tokens),
    latency_ms integer CHECK (latency_ms >= 0),
    finish_reason text CHECK (finish_reason COLLATE "C" ~ '^[a-zA-Z0-9_-]{1,64}$'),
    UNIQUE (project_id, run_id, turn),
    CHECK ((status = 'reserved') = (finalized_at IS NULL)),
    CHECK ((status = 'guard_blocked') = (reserved_nusd = 0)),
    CHECK ((reserved_nusd > 0) = (dispatch_before IS NOT NULL AND uncertain_after IS NOT NULL)),
    CHECK (status <> 'reserved' OR cost_nusd IS NULL),
    CHECK (status NOT IN ('guard_blocked', 'ok', 'invalid_json', 'length') OR cost_nusd IS NOT NULL),
    CHECK (http_status NOT IN (402, 403, 404) OR status = 'provider_error')
);

CREATE INDEX llm_calls_lane_started_idx ON public.llm_calls (lane, started_at);
CREATE INDEX llm_calls_project_started_idx ON public.llm_calls (project_id, started_at, id);
CREATE INDEX llm_calls_attempts_idx ON public.llm_calls (lane, id DESC) WHERE reserved_nusd > 0;

ALTER TABLE public.llm_calls ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.llm_calls FORCE ROW LEVEL SECURITY;
CREATE POLICY llm_calls_project ON public.llm_calls
    USING (project_id = nullif(current_setting('bind.project_id', true), '')::bigint);
-- The migration owner needs a cross-project read for global caps and the breaker.
CREATE POLICY llm_calls_system_read ON public.llm_calls FOR SELECT TO CURRENT_USER USING (true);

-- A project purge removes its call details while preserving spend in the active budget windows.
CREATE TABLE public.llm_purged_spend (
    lane text NOT NULL,
    started_at timestamptz NOT NULL,
    purpose text NOT NULL,
    budget_cost_nusd numeric NOT NULL
        CHECK (budget_cost_nusd > 0 AND scale(budget_cost_nusd) IS NOT DISTINCT FROM 0),
    cost_nusd numeric NOT NULL
        CHECK (cost_nusd BETWEEN 0 AND budget_cost_nusd AND scale(cost_nusd) IS NOT DISTINCT FROM 0),
    PRIMARY KEY (lane, started_at, purpose)
);

CREATE FUNCTION public.llm_preserve_purged_spend() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
    INSERT INTO public.llm_purged_spend AS spend (lane, started_at, purpose, budget_cost_nusd, cost_nusd)
    VALUES (OLD.lane, OLD.started_at, OLD.purpose, OLD.budget_cost_nusd, coalesce(OLD.cost_nusd, 0))
    ON CONFLICT (lane, started_at, purpose) DO UPDATE SET
        budget_cost_nusd = spend.budget_cost_nusd + excluded.budget_cost_nusd,
        cost_nusd = spend.cost_nusd + excluded.cost_nusd;
    RETURN NULL;
END;
$$;

CREATE TRIGGER llm_preserve_purged_spend
    AFTER DELETE ON public.llm_calls FOR EACH ROW
    WHEN (OLD.budget_cost_nusd > 0 AND OLD.started_at > statement_timestamp() - interval '169 hours')
    EXECUTE FUNCTION public.llm_preserve_purged_spend();

CREATE TABLE public.llm_controls (
    lane text PRIMARY KEY CHECK (lane IN ('background', 'chat')),
    daily_limit_nusd bigint CHECK (daily_limit_nusd >= 0),
    default_project_daily_nusd bigint CHECK (default_project_daily_nusd >= 0),
    paused boolean NOT NULL DEFAULT false,
    halt_reason text CHECK (halt_reason IN ('routing', 'credits', 'cost_overrun')),
    halted_at timestamptz,
    retry_after timestamptz,
    probe_call_id bigint,
    probe_until timestamptz,
    sample_after_id bigint NOT NULL DEFAULT 0,
    CHECK ((halt_reason IS NULL) = (halted_at IS NULL)),
    CHECK ((probe_call_id IS NULL) = (probe_until IS NULL))
);
-- Budget configuration is an operator action. Absent limits deny admission.
INSERT INTO public.llm_controls (lane) VALUES ('background'), ('chat');

CREATE TABLE public.llm_project_limits (
    project_id bigint NOT NULL REFERENCES public.projects (id) ON DELETE CASCADE,
    lane text NOT NULL REFERENCES public.llm_controls (lane),
    daily_limit_nusd bigint NOT NULL CHECK (daily_limit_nusd >= 0),
    PRIMARY KEY (project_id, lane)
);
ALTER TABLE public.llm_project_limits ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.llm_project_limits FORCE ROW LEVEL SECURITY;
CREATE POLICY llm_project_limits_scope ON public.llm_project_limits TO CURRENT_USER
    USING (project_id = nullif(current_setting('bind.project_id', true), '')::bigint);

CREATE TABLE public.llm_purpose_limits (
    purpose text PRIMARY KEY,
    daily_limit_nusd bigint NOT NULL CHECK (daily_limit_nusd >= 0)
);

CREATE FUNCTION public.llm_lock_meter() RETURNS void
LANGUAGE plpgsql SET search_path = pg_catalog AS $$
DECLARE
    locked_lanes integer;
BEGIN
    IF current_setting('transaction_isolation') <> 'read committed' THEN
        RAISE EXCEPTION 'LLM metering requires READ COMMITTED' USING ERRCODE = '25001';
    END IF;
    -- Hold both rows in fixed order. Each following statement sees the winner's committed ledger.
    SELECT count(*) INTO locked_lanes FROM (
        SELECT lane FROM public.llm_controls ORDER BY lane FOR UPDATE
    ) AS locked;
    IF locked_lanes <> 2 THEN
        RAISE EXCEPTION 'LLM metering controls are missing';
    END IF;
END;
$$;

CREATE FUNCTION public.llm_require_project(p_project bigint) RETURNS void
LANGUAGE plpgsql STABLE SET search_path = pg_catalog AS $$
BEGIN
    IF p_project IS NULL OR p_project IS DISTINCT FROM nullif(current_setting('bind.project_id', true), '')::bigint THEN
        RAISE EXCEPTION 'LLM metering project scope mismatch' USING ERRCODE = '42501';
    END IF;
END;
$$;

CREATE FUNCTION public.llm_reserve(
    p_project bigint, p_run uuid, p_turn integer, p_purpose text, p_tier text, p_model text,
    p_shapes integer, p_reserved_nusd bigint
) RETURNS TABLE (decision text, dispatch_window_ms bigint)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
    prior public.llm_calls%ROWTYPE;
    controls public.llm_controls%ROWTYPE;
    call_lane text := CASE WHEN split_part(p_purpose, '.', 1) = 'chat' THEN 'chat' ELSE 'background' END;
    now_at timestamptz;
    day_at timestamptz;
    dispatch_at timestamptz;
    uncertain_at timestamptz;
    admitted_id bigint;
    project_cap bigint;
    purpose_cap bigint;
    project_used numeric;
    purpose_used numeric;
    lane_used numeric;
    fast_calls bigint;
    strong_runs bigint;
    same_run boolean;
    sample_size bigint;
    failures bigint;
    hour_cost numeric;
    baseline_cost numeric;
BEGIN
    PERFORM public.llm_require_project(p_project);
    PERFORM public.llm_lock_meter();
    now_at := clock_timestamp();
    day_at := date_trunc('day', now_at, 'UTC');

    SELECT * INTO prior FROM public.llm_calls
    WHERE project_id = p_project AND run_id = p_run AND turn = p_turn;
    IF FOUND THEN
        IF (prior.purpose, prior.tier, prior.model, prior.shapes, prior.reserved_nusd)
           IS DISTINCT FROM (p_purpose, p_tier, p_model, p_shapes, p_reserved_nusd) THEN
            RAISE EXCEPTION 'LLM attempt key already has a different request' USING ERRCODE = '23505';
        END IF;
        RETURN QUERY SELECT 'duplicate', NULL::bigint;
        RETURN;
    END IF;

    IF p_reserved_nusd = 0 THEN
        INSERT INTO public.llm_calls (project_id, run_id, turn, purpose, tier, model, shapes,
            started_at, finalized_at, status, reserved_nusd, cost_nusd)
        VALUES (p_project, p_run, p_turn, p_purpose, p_tier, p_model, p_shapes,
            now_at, now_at, 'guard_blocked', 0, 0);
        RETURN QUERY SELECT 'guard_blocked', NULL::bigint;
        RETURN;
    END IF;

    IF p_reserved_nusd IS NULL OR p_reserved_nusd < 0 THEN
        RAISE EXCEPTION 'LLM reservation must be a positive upper bound' USING ERRCODE = '22023';
    END IF;

    SELECT * INTO STRICT controls FROM public.llm_controls WHERE lane = call_lane;
    IF controls.paused OR controls.halt_reason IS NOT NULL THEN
        RETURN QUERY SELECT 'breaker_open', NULL::bigint;
        RETURN;
    END IF;

    IF controls.probe_until <= now_at THEN
        UPDATE public.llm_controls
        SET probe_call_id = NULL, probe_until = NULL, retry_after = controls.probe_until + interval '60 seconds'
        WHERE lane = call_lane RETURNING * INTO controls;
    END IF;
    IF controls.retry_after > now_at OR controls.probe_call_id IS NOT NULL THEN
        RETURN QUERY SELECT 'breaker_open', NULL::bigint;
        RETURN;
    END IF;

    SELECT daily_limit_nusd INTO purpose_cap FROM public.llm_purpose_limits WHERE purpose = p_purpose;
    SELECT daily_limit_nusd INTO project_cap FROM public.llm_project_limits
    WHERE project_id = p_project AND lane = call_lane;
    project_cap := coalesce(project_cap, controls.default_project_daily_nusd);
    IF project_cap IS NULL OR purpose_cap IS NULL OR controls.daily_limit_nusd IS NULL THEN
        RETURN QUERY SELECT 'unconfigured', NULL::bigint;
        RETURN;
    END IF;

    SELECT coalesce(sum(budget_cost_nusd), 0),
           coalesce(sum(budget_cost_nusd) FILTER (WHERE purpose = p_purpose), 0),
           coalesce(sum(budget_cost_nusd) FILTER (WHERE project_id = p_project), 0)
    INTO lane_used, purpose_used, project_used
    FROM (
        SELECT project_id, purpose, budget_cost_nusd::numeric FROM public.llm_calls
        WHERE lane = call_lane AND started_at >= day_at
        UNION ALL
        SELECT NULL::bigint, purpose, budget_cost_nusd FROM public.llm_purged_spend
        WHERE lane = call_lane AND started_at >= day_at
    ) AS daily;

    IF lane_used + p_reserved_nusd > controls.daily_limit_nusd THEN
        RETURN QUERY SELECT 'global_budget', NULL::bigint;
        RETURN;
    ELSIF purpose_used + p_reserved_nusd > purpose_cap THEN
        RETURN QUERY SELECT 'purpose_budget', NULL::bigint;
        RETURN;
    ELSIF project_used + p_reserved_nusd > project_cap THEN
        RETURN QUERY SELECT 'project_budget', NULL::bigint;
        RETURN;
    END IF;

    IF split_part(p_purpose, '.', 1) = 'structure' THEN
        SELECT count(*) FILTER (WHERE tier = 'fast'),
               count(DISTINCT run_id) FILTER (WHERE tier = 'strong'),
               coalesce(bool_or(run_id = p_run AND tier = 'strong'), false)
        INTO fast_calls, strong_runs, same_run FROM public.llm_calls
        WHERE project_id = p_project AND started_at >= day_at AND reserved_nusd > 0
            AND split_part(purpose, '.', 1) = 'structure';
        IF (p_tier = 'fast' AND fast_calls >= 500) OR
           (p_tier = 'strong' AND strong_runs >= 20 AND NOT same_run) THEN
            RETURN QUERY SELECT 'tier_budget', NULL::bigint;
            RETURN;
        END IF;
    END IF;

    IF call_lane = 'background' THEN
        -- The baseline is the 168 hours immediately before the current one-hour window.
        SELECT coalesce(sum(cost_nusd) FILTER (WHERE started_at > now_at - interval '1 hour'), 0),
               coalesce(sum(cost_nusd) FILTER (WHERE started_at <= now_at - interval '1 hour'), 0)
        INTO hour_cost, baseline_cost
        FROM (
            SELECT started_at, cost_nusd::numeric FROM public.llm_calls
            WHERE lane = call_lane AND started_at > now_at - interval '169 hours' AND cost_nusd > 0
            UNION ALL
            SELECT started_at, cost_nusd FROM public.llm_purged_spend
            WHERE lane = call_lane AND started_at > now_at - interval '169 hours' AND cost_nusd > 0
        ) AS spend;
        IF baseline_cost > 0 AND hour_cost * 168 > baseline_cost * 5 THEN
            RETURN QUERY SELECT 'spend_spike', NULL::bigint;
            RETURN;
        END IF;
        IF controls.retry_after IS NULL THEN
            SELECT count(*), count(*) FILTER (WHERE status <> 'ok') INTO sample_size, failures
            FROM (
                SELECT status FROM public.llm_calls
                WHERE lane = call_lane AND reserved_nusd > 0 AND id > controls.sample_after_id
                    AND (finalized_at IS NOT NULL OR uncertain_after <= now_at)
                ORDER BY id DESC LIMIT 20
            ) AS recent;
            IF sample_size = 20 AND failures > 10 THEN
                UPDATE public.llm_controls SET retry_after = now_at + interval '60 seconds'
                WHERE lane = call_lane;
                RETURN QUERY SELECT 'breaker_open', NULL::bigint;
                RETURN;
            END IF;
        END IF;
    END IF;

    dispatch_at := least(now_at + interval '30 seconds', day_at + interval '24 hours');
    uncertain_at := dispatch_at + interval '150 seconds';
    INSERT INTO public.llm_calls (project_id, run_id, turn, purpose, tier, model, shapes,
        started_at, dispatch_before, uncertain_after, status, reserved_nusd)
    VALUES (p_project, p_run, p_turn, p_purpose, p_tier, p_model, p_shapes,
        now_at, dispatch_at, uncertain_at, 'reserved', p_reserved_nusd)
    RETURNING id INTO admitted_id;
    IF controls.retry_after IS NOT NULL THEN
        UPDATE public.llm_controls SET probe_call_id = admitted_id, probe_until = uncertain_at
        WHERE lane = call_lane;
    END IF;
    RETURN QUERY SELECT 'admitted', floor(extract(epoch FROM dispatch_at - now_at) * 1000)::bigint;
END;
$$;

CREATE FUNCTION public.llm_finalize(
    p_project bigint, p_run uuid, p_turn integer, p_status text, p_cost_nusd bigint,
    p_provider text, p_http_status integer, p_prompt integer, p_cached integer, p_completion integer,
    p_reasoning integer, p_latency_ms integer, p_finish_reason text
) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
    prior public.llm_calls%ROWTYPE;
    now_at timestamptz;
BEGIN
    PERFORM public.llm_require_project(p_project);
    PERFORM public.llm_lock_meter();
    now_at := clock_timestamp();

    SELECT * INTO prior FROM public.llm_calls
    WHERE project_id = p_project AND run_id = p_run AND turn = p_turn;
    IF NOT FOUND THEN
        RETURN 'unknown_attempt';
    END IF;
    IF prior.status <> 'reserved' THEN
        IF prior.status <> 'guard_blocked' AND
           (prior.status, prior.cost_nusd, prior.provider, prior.http_status, prior.prompt_tokens,
            prior.cached_tokens, prior.completion_tokens, prior.reasoning_tokens, prior.latency_ms, prior.finish_reason)
           IS NOT DISTINCT FROM
           (p_status, p_cost_nusd, p_provider, p_http_status, p_prompt,
            p_cached, p_completion, p_reasoning, p_latency_ms, p_finish_reason) THEN
            RETURN 'duplicate';
        END IF;
        RETURN 'conflict';
    END IF;
    IF p_status IS NULL OR p_status NOT IN ('ok', 'timeout', 'invalid_json', 'length', 'provider_error') THEN
        RAISE EXCEPTION 'invalid LLM final status' USING ERRCODE = '22023';
    END IF;

    UPDATE public.llm_calls SET status = p_status, cost_nusd = p_cost_nusd, provider = p_provider,
        http_status = p_http_status, prompt_tokens = p_prompt, cached_tokens = p_cached,
        completion_tokens = p_completion, reasoning_tokens = p_reasoning,
        latency_ms = p_latency_ms, finish_reason = p_finish_reason, finalized_at = now_at
    WHERE project_id = p_project AND id = prior.id;

    IF p_http_status IN (403, 404) THEN
        UPDATE public.llm_controls SET halt_reason = 'routing', halted_at = now_at
        WHERE halt_reason IS DISTINCT FROM 'routing';
    ELSIF p_http_status = 402 THEN
        UPDATE public.llm_controls SET halt_reason = 'credits', halted_at = now_at
        WHERE lane = 'background' AND halt_reason IS NULL;
    END IF;
    IF p_cost_nusd > prior.reserved_nusd THEN
        UPDATE public.llm_controls SET halt_reason = 'cost_overrun', halted_at = now_at
        WHERE lane = prior.lane AND halt_reason IS NULL;
    END IF;

    -- Only the assigned probe may close the breaker. An expired request is an uncertain failure.
    UPDATE public.llm_controls SET
        sample_after_id = CASE WHEN p_status = 'ok' AND probe_until > now_at THEN prior.id ELSE sample_after_id END,
        retry_after = CASE
            WHEN probe_until <= now_at THEN probe_until + interval '60 seconds'
            WHEN p_status = 'ok' THEN NULL
            ELSE now_at + interval '60 seconds'
        END,
        probe_call_id = NULL, probe_until = NULL
    WHERE lane = prior.lane AND probe_call_id = prior.id;

    RETURN 'finalized';
END;
$$;

CREATE VIEW public.llm_call_details WITH (security_invoker = true) AS
SELECT id, project_id, run_id, turn, purpose, lane, tier, model, provider, shapes,
    started_at, finalized_at,
    CASE WHEN status = 'reserved' AND uncertain_after <= statement_timestamp() THEN 'uncertain'
        ELSE status END AS status,
    (reserved_nusd > 0 AND cost_nusd IS NULL AND
        (finalized_at IS NOT NULL OR uncertain_after <= statement_timestamp())) AS cost_uncertain,
    prompt_tokens, cached_tokens, completion_tokens, reasoning_tokens,
    cost_nusd, cost_usd, reserved_nusd, budget_cost_nusd, latency_ms, finish_reason, http_status
FROM public.llm_calls;

CREATE VIEW public.llm_daily_usage WITH (security_invoker = true) AS
SELECT project_id, (started_at AT TIME ZONE 'UTC')::date AS usage_day, lane, purpose, tier,
    count(*) FILTER (WHERE reserved_nusd > 0) AS call_count,
    count(*) FILTER (WHERE status = 'guard_blocked') AS guard_blocked_count,
    count(*) FILTER (WHERE cost_uncertain) AS uncertain_count,
    coalesce(sum(cost_nusd), 0) AS recorded_cost_nusd,
    coalesce(sum(cost_usd), 0) AS recorded_cost_usd,
    sum(budget_cost_nusd) AS budget_cost_nusd
FROM public.llm_call_details GROUP BY project_id, usage_day, lane, purpose, tier;

REVOKE ALL ON FUNCTION public.llm_preserve_purged_spend(), public.llm_lock_meter(),
    public.llm_require_project(bigint),
    public.llm_reserve(bigint, uuid, integer, text, text, text, integer, bigint),
    public.llm_finalize(bigint, uuid, integer, text, bigint, text, integer,
        integer, integer, integer, integer, integer, text) FROM PUBLIC;
REVOKE ALL ON public.llm_calls, public.llm_project_limits, public.llm_purpose_limits,
    public.llm_purged_spend, public.llm_controls, public.llm_call_details, public.llm_daily_usage FROM PUBLIC;

DO $$
BEGIN
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'bind_worker') THEN
        GRANT EXECUTE ON FUNCTION public.llm_reserve(bigint, uuid, integer, text, text, text, integer, bigint),
            public.llm_finalize(bigint, uuid, integer, text, bigint, text, integer,
                integer, integer, integer, integer, integer, text) TO bind_worker;
    END IF;
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'bind_api') THEN
        GRANT SELECT ON public.llm_calls, public.llm_call_details, public.llm_daily_usage TO bind_api;
    END IF;
END;
$$;
