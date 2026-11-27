CREATE OR REPLACE FUNCTION public.llm_reserve(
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

DROP FUNCTION public.project_model_processing_set(bigint, bigint, boolean, inet, text);
DROP FUNCTION public.project_model_processing_read(bigint);
DROP TABLE public.project_model_processing;
