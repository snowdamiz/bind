ALTER TABLE public.dashboard_runs
    ADD COLUMN arrange_job_id uuid CHECK (arrange_job_id IS NULL OR trigger = 'user_request');

CREATE FUNCTION public.dashboard_request_run(p_project bigint, p_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
    actor uuid := nullif(current_setting('bind.user_id', true), '')::uuid;
    admission text;
    receipt jsonb;
BEGIN
    IF actor IS NULL THEN
        RETURN '{"admission":"actor_denied"}';
    END IF;
    admission := public.dashboard_run_admit(p_project, p_id, 'user_request', actor, '{}'::jsonb);
    IF admission NOT IN ('admitted', 'replay') THEN
        RETURN jsonb_build_object('admission', admission);
    END IF;

    SELECT jsonb_build_object(
        'admission', admission, 'run_id', run.id, 'cutoff_ns', run.cutoff_ns::text,
        'base_revision', run.base_revision::text, 'run_status', state,
        'dispatch', CASE WHEN run.arrange_job_id IS NOT NULL THEN 'enqueued'
                         WHEN state = 'active' THEN 'pending' ELSE 'not_enqueued' END,
        'arrange_job_id', run.arrange_job_id,
        'suggested', CASE WHEN state = 'finished' THEN run.stages #> '{8,evidence,suggested}' END
    ) INTO STRICT receipt
    -- Admission holds a share lock on the deletion epoch through this receipt.
    FROM public.dashboard_runs AS run
    JOIN public.deletion_project_epochs AS deletion ON deletion.project_id = run.project_id
    CROSS JOIN LATERAL (SELECT CASE
        WHEN run.deletion_epoch <> deletion.epoch THEN 'deletion_changed'
        WHEN run.status = 'active' AND run.admitted_at <= clock_timestamp() - interval '24 hours' THEN 'expired'
        ELSE run.status END AS state) AS current_state
    WHERE (run.project_id, run.id) = (p_project, p_id) AND run.trigger = 'user_request' AND run.requested_by = actor;
    RETURN receipt;
END;
$$;

-- Use the active-project index for idle polls. Take the admission lock only when
-- there is work, then recheck under that lock before the caller enqueues.
CREATE FUNCTION public.dashboard_pending_user_request(p_project bigint)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
    pending uuid;
BEGIN
    IF p_project IS DISTINCT FROM public.event_visibility_project() OR NOT EXISTS (
        SELECT FROM public.dashboard_runs WHERE project_id = p_project AND status = 'active'
            AND trigger = 'user_request' AND arrange_job_id IS NULL
            AND admitted_at > clock_timestamp() - interval '24 hours'
    ) THEN
        RETURN NULL;
    END IF;
    IF NOT public.dashboard_run_lock_project(p_project) THEN
        RETURN NULL;
    END IF;
    SELECT id INTO pending FROM public.dashboard_runs WHERE project_id = p_project AND status = 'active'
        AND trigger = 'user_request' AND arrange_job_id IS NULL
        AND admitted_at > clock_timestamp() - interval '24 hours';
    RETURN pending;
END;
$$;

-- The trusted producer calls this in the same transaction as Jobs.enqueue_in.
CREATE FUNCTION public.dashboard_mark_user_request_enqueued(p_project bigint, p_id uuid, p_job uuid)
RETURNS boolean LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog AS $$
    WITH marked AS (
        UPDATE public.dashboard_runs SET arrange_job_id = p_job
        WHERE (project_id, id) = (p_project, p_id) AND project_id = public.event_visibility_project()
          AND trigger = 'user_request' AND status = 'active' AND p_job IS NOT NULL
          AND (arrange_job_id IS NULL OR arrange_job_id = p_job)
        RETURNING id
    ) SELECT EXISTS (SELECT FROM marked)
$$;

REVOKE ALL ON FUNCTION public.dashboard_request_run(bigint, uuid),
    public.dashboard_pending_user_request(bigint),
    public.dashboard_mark_user_request_enqueued(bigint, uuid, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.dashboard_request_run(bigint, uuid) TO bind_api;
GRANT EXECUTE ON FUNCTION public.dashboard_pending_user_request(bigint),
    public.dashboard_mark_user_request_enqueued(bigint, uuid, uuid) TO bind_worker;
