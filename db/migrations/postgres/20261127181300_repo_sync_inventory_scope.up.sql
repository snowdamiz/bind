CREATE FUNCTION public.repo_sync_read_inventory_scope(p_context jsonb)
RETURNS TABLE (revision bigint, project_id bigint, org_id uuid, installation_id bigint,
               repository_id bigint, git_ref text, deletion_epoch bigint, generation text,
               head_sha public.repo_git_sha, extractor_version integer)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    args jsonb := p_context->'args';
    candidate text := args->>'revision';
    run public.repo_sync_runs%ROWTYPE;
    previous_org text := coalesce(current_setting('bind.org_id', true), '');
    previous_project text := coalesce(current_setting('bind.project_id', true), '');
BEGIN
    -- The lookup runs before any writes or row locks on its own connection.
    -- An uncommitted enqueue or claim in this transaction cannot authorize I/O.
    IF pg_current_xact_id_if_assigned() IS NOT NULL THEN
        RAISE EXCEPTION 'repo.sync inventory scope requires a fresh transaction' USING ERRCODE = '25001';
    END IF;
    IF jsonb_typeof(args->'revision') IS DISTINCT FROM 'number'
       OR candidate COLLATE "C" !~ '^[1-9][0-9]{0,18}$'
       OR NOT pg_input_is_valid(candidate, 'bigint')
       OR args IS DISTINCT FROM jsonb_build_object('phase', 'inventory', 'revision', args->'revision')
    THEN
        RAISE EXCEPTION 'invalid repo.sync inventory args' USING ERRCODE = '22023';
    END IF;

    SELECT admitted.* INTO run
    FROM mesh_jobs.receipts AS receipt
    JOIN public.repo_sync_runs AS admitted ON admitted.revision = candidate::bigint
    WHERE receipt.namespace = 'bind-github'
        AND receipt.request_key = 'repo.sync.inventory.v1/' || candidate
        AND receipt.receipt->>'id' = p_context->>'id'
        AND receipt.receipt->>'effect_key' = p_context->>'effect_key'
        AND receipt.receipt->'inserted' = 'true'::jsonb
        AND receipt.receipt->'conflict' = 'false'::jsonb;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'repo.sync inventory scope requires the admitted Jobs phase' USING ERRCODE = '42501';
    END IF;

    PERFORM set_config('bind.org_id', run.org_id::text, true),
            set_config('bind.project_id', run.project_id::text, true);
    -- The fence takes target, ref, then Jobs locks and samples the lease clock.
    PERFORM public.repo_sync_lock_inventory_phase(p_context, run.revision);

    -- Check the rest of the pinned claim envelope while its Jobs row is locked.
    IF NOT EXISTS (
        SELECT FROM mesh_jobs.jobs AS job
        WHERE job.namespace = 'bind-github' AND job.id = (p_context->>'id')::uuid
            AND to_jsonb(job.max_attempts) = p_context->'max_attempts'
            AND job.tags = p_context->'tags'
            AND p_context - ARRAY['id', 'effect_key', 'worker', 'version', 'queue', 'args',
                 'attempt', 'max_attempts', 'metadata', 'tags', 'scheduled_at_ms'] = '{}'::jsonb
    ) OR NOT public.lock_repo_sync_index_attempt(p_context) THEN
        RAISE EXCEPTION 'repo.sync inventory scope requires the original live Jobs claim' USING ERRCODE = '42501';
    END IF;

    RETURN QUERY SELECT run.revision, run.project_id, run.org_id, run.installation_id,
        run.repo_id, run.git_ref, run.deletion_epoch, run.generation, run.head_sha, run.extractor_version;
    PERFORM set_config('bind.org_id', previous_org, true),
            set_config('bind.project_id', previous_project, true);
END;
$$;

REVOKE ALL ON FUNCTION public.repo_sync_read_inventory_scope(jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.repo_sync_read_inventory_scope(jsonb) TO bind_worker;
