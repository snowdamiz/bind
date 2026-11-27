-- The deployment initializes Jobs v1 in this database as bind_migrator.
-- PL/pgSQL resolves the Jobs relation at execution so migrations can run first.
CREATE FUNCTION public.lock_repo_sync_index_attempt(p_context jsonb) RETURNS boolean
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    lease_deadline bigint;
    started_at bigint;
    attempt_timeout bigint;
    now_at bigint;
BEGIN
    IF current_setting('transaction_isolation') <> 'read committed'
        OR p_context->>'worker' IS DISTINCT FROM 'repo.sync'
        OR p_context->'version' IS DISTINCT FROM '1'::jsonb
        OR p_context->>'queue' IS DISTINCT FROM 'github'
    THEN
        RETURN false;
    END IF;

    SELECT j.lease_expires_at_ms, j.attempted_at_ms, j.timeout_ms
        INTO lease_deadline, started_at, attempt_timeout
    FROM mesh_jobs.jobs AS j
    WHERE j.namespace = 'bind-github' AND j.queue = 'github'
        AND j.id = (p_context->>'id')::uuid
        AND j.id::text || '/' || j.run::text = p_context->>'effect_key'
        AND to_jsonb(j.attempt) = p_context->'attempt'
        AND j.worker = 'repo.sync' AND j.version = 1 AND j.args = p_context->'args'
        AND to_jsonb(j.scheduled_at_ms) = p_context->'scheduled_at_ms'
        -- Snooze allows another lease to reuse the attempt number on this pin.
        AND j.metadata = p_context->'metadata' AND NOT (j.metadata ? 'snoozed')
        AND j.state = 'executing' AND j.cancel_requested_at_ms IS NULL
    FOR NO KEY UPDATE OF j NOWAIT;

    IF NOT FOUND THEN RETURN false; END IF;
    -- Sample the clock after locking, including when a table lock delayed the query.
    now_at := floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint;
    RETURN (lease_deadline > now_at AND started_at <= now_at
            AND now_at - started_at < attempt_timeout) IS TRUE;
END;
$$;

REVOKE ALL ON FUNCTION public.lock_repo_sync_index_attempt(jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.lock_repo_sync_index_attempt(jsonb) TO bind_worker;
