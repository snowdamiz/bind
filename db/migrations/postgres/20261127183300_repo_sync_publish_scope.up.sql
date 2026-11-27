CREATE FUNCTION public.repo_sync_lock_publish_scope(p_context jsonb)
RETURNS SETOF public.repo_sync_run_result
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    args jsonb := p_context->'args';
    candidate text := args->>'revision';
    run public.repo_sync_runs%ROWTYPE;
    old_org text := coalesce(current_setting('bind.org_id', true), '');
    old_project text := coalesce(current_setting('bind.project_id', true), '');
BEGIN
    IF pg_current_xact_id_if_assigned() IS NOT NULL THEN
        RAISE EXCEPTION 'repo.sync publish scope requires a fresh transaction' USING ERRCODE = '25001';
    END IF;
    IF jsonb_typeof(args->'revision') IS DISTINCT FROM 'number'
        OR candidate COLLATE "C" !~ '^[1-9][0-9]{0,18}$'
        OR NOT pg_input_is_valid(candidate, 'bigint')
        OR args IS DISTINCT FROM jsonb_build_object('phase', 'publish', 'revision', args->'revision')
    THEN
        RAISE EXCEPTION 'invalid repo.sync publish args' USING ERRCODE = '22023';
    END IF;
    IF NOT EXISTS (
        SELECT FROM mesh_jobs.receipts AS receipt
        WHERE receipt.namespace = 'bind-github'
            AND receipt.request_key = 'repo.sync.publish.v1/' || candidate
            AND receipt.receipt->>'id' = p_context->>'id'
            AND receipt.receipt->>'effect_key' = p_context->>'effect_key'
            AND receipt.receipt->'inserted' = 'true'::jsonb
            AND receipt.receipt->'conflict' = 'false'::jsonb
    ) THEN
        RAISE EXCEPTION 'repo.sync publication requires the admitted Jobs phase' USING ERRCODE = '42501';
    END IF;
    SELECT * INTO run FROM public.repo_sync_runs WHERE revision = candidate::bigint;
    IF NOT FOUND THEN RETURN; END IF;
    PERFORM set_config('bind.org_id', run.org_id::text, true),
            set_config('bind.project_id', run.project_id::text, true);
    IF public.repo_sync_lock_revision(run.revision, false) THEN
        IF NOT public.lock_repo_sync_index_attempt(p_context) OR NOT EXISTS (
            SELECT FROM mesh_jobs.jobs AS job
            WHERE job.namespace = 'bind-github' AND job.id = (p_context->>'id')::uuid
                AND to_jsonb(job.max_attempts) = p_context->'max_attempts'
                AND job.tags = p_context->'tags'
                AND p_context - ARRAY['id', 'effect_key', 'worker', 'version', 'queue', 'args',
                    'attempt', 'max_attempts', 'metadata', 'tags', 'scheduled_at_ms'] = '{}'::jsonb
        ) THEN
            RAISE EXCEPTION 'repo.sync publication requires the original live Jobs claim' USING ERRCODE = '42501';
        END IF;
        SELECT * INTO STRICT run FROM public.repo_sync_runs WHERE revision = candidate::bigint;
        IF run.state = 'accepted' OR (run.state = 'active' AND EXISTS (
            SELECT FROM public.repo_sync_refs AS ref WHERE ref.current_revision = run.revision
                AND (ref.project_id, ref.repo_id, ref.git_ref) = (run.project_id, run.repo_id, run.git_ref)
        )) THEN
            IF NOT EXISTS (
                SELECT FROM public.repo_sync_inventory_seals AS seal WHERE seal.revision = run.revision
                    AND (run.state = 'active' OR seal.inventory_digest = run.inventory_digest)
            ) THEN
                RAISE EXCEPTION 'repo.sync publication requires a sealed inventory' USING ERRCODE = '55000';
            END IF;
            RETURN QUERY SELECT * FROM public.repo_sync_run_result WHERE revision = run.revision;
        END IF;
    END IF;
    PERFORM set_config('bind.org_id', old_org, true),
            set_config('bind.project_id', old_project, true);
END;
$$;

REVOKE ALL ON FUNCTION public.repo_sync_lock_publish_scope(jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.repo_sync_lock_publish_scope(jsonb) TO bind_worker;
