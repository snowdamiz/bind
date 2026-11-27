CREATE TABLE public.event_rollup_verified_epochs (
    project_id bigint NOT NULL REFERENCES public.projects (id) ON DELETE CASCADE,
    event_id bigint NOT NULL CHECK (event_id > 0),
    env text NOT NULL CHECK (octet_length(env) <= 1024),
    minute public.event_rollup_minute NOT NULL,
    epoch bigint NOT NULL CHECK (epoch >= 0),
    PRIMARY KEY (project_id, event_id, env, minute)
);

-- The journal writer locks the same row for update before advancing the epoch.
CREATE FUNCTION public.event_lock_rollup_deletion_epoch(p_project bigint, p_epoch bigint)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    locked_epoch bigint;
BEGIN
    IF p_project IS NULL OR p_project IS DISTINCT FROM public.event_visibility_project() THEN
        RAISE EXCEPTION 'rollup epoch requires matching project and organization scopes' USING ERRCODE = '42501';
    END IF;
    SELECT epoch INTO locked_epoch FROM public.deletion_project_epochs
    WHERE project_id = p_project AND org_id = nullif(current_setting('bind.org_id', true), '')::uuid
    FOR SHARE;
    IF NOT FOUND OR locked_epoch IS DISTINCT FROM p_epoch THEN
        RETURN false;
    END IF;
    RETURN EXISTS (
        SELECT FROM public.deletion_read_snapshot(p_project) AS snapshot
        WHERE snapshot.epoch = locked_epoch
          AND (snapshot.decision = 'project_deleted' OR (
              snapshot.decision = 'exclude_records' AND jsonb_array_length(snapshot.rec_seqs) <= 1024
          ))
    );
END;
$$;

-- Call after the exact dirty claim and both terminal ClickHouse acknowledgments.
-- Recording the epoch, clearing dirty work, and releasing the reservation commit together.
CREATE FUNCTION public.event_finish_rollup_epoch_refresh(
    p_project bigint, p_event bigint, p_env text, p_minute public.event_rollup_minute,
    p_attempt uuid, p_epoch bigint
) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
BEGIN
    IF NOT public.event_lock_rollup_deletion_epoch(p_project, p_epoch) OR EXISTS (
        SELECT FROM public.rollup_dirty WHERE (project_id, event_id, env, minute) = (p_project, p_event, p_env, p_minute)
    ) THEN
        RAISE EXCEPTION 'rollup refresh no longer owns the current bucket and epoch' USING ERRCODE = '55000';
    END IF;
    IF NOT public.event_release_rollup_write(p_project, p_event, p_env, p_minute, p_attempt) THEN
        RAISE EXCEPTION 'rollup refresh no longer owns the write reservation' USING ERRCODE = '55000';
    END IF;
    INSERT INTO public.event_rollup_verified_epochs(project_id, event_id, env, minute, epoch)
        VALUES (p_project, p_event, p_env, p_minute, p_epoch)
    ON CONFLICT (project_id, event_id, env, minute) DO UPDATE SET epoch = EXCLUDED.epoch;
END;
$$;

-- Missing, dirty, reserved, or old-epoch buckets must be read from visible base rows.
CREATE FUNCTION public.event_rollup_verified_epoch(
    p_project bigint, p_event bigint, p_env text, p_minute public.event_rollup_minute
) RETURNS bigint LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
AS $$
    SELECT verified.epoch
    FROM public.event_rollup_verified_epochs AS verified
    JOIN public.deletion_read_snapshot(p_project) AS snapshot ON snapshot.epoch = verified.epoch
    WHERE (verified.project_id, verified.event_id, verified.env, verified.minute) = (p_project, p_event, p_env, p_minute)
      AND snapshot.decision = 'exclude_records'
      AND NOT EXISTS (
          SELECT FROM public.rollup_dirty WHERE (project_id, event_id, env, minute) = (p_project, p_event, p_env, p_minute)
      )
      AND NOT EXISTS (
          SELECT FROM public.event_rollup_write_attempts
          WHERE (project_id, event_id, env, minute) = (p_project, p_event, p_env, p_minute)
      )
$$;

REVOKE ALL ON public.event_rollup_verified_epochs FROM PUBLIC;
REVOKE ALL ON FUNCTION public.event_lock_rollup_deletion_epoch(bigint, bigint),
    public.event_finish_rollup_epoch_refresh(bigint, bigint, text, public.event_rollup_minute, uuid, bigint),
    public.event_rollup_verified_epoch(bigint, bigint, text, public.event_rollup_minute) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.event_lock_rollup_deletion_epoch(bigint, bigint),
    public.event_finish_rollup_epoch_refresh(bigint, bigint, text, public.event_rollup_minute, uuid, bigint) TO bind_worker;
GRANT EXECUTE ON FUNCTION public.event_rollup_verified_epoch(bigint, bigint, text, public.event_rollup_minute)
    TO bind_api, bind_worker;
