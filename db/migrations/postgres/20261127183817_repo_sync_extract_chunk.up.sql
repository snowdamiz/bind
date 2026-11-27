CREATE TABLE public.repo_sync_extract_receipts (
    revision bigint NOT NULL REFERENCES public.repo_sync_inventory_seals ON DELETE CASCADE,
    chunk_no integer NOT NULL CHECK (chunk_no > 0),
    inventory_digest text COLLATE "C" NOT NULL,
    job_id uuid NOT NULL,
    effect_key text COLLATE "C" NOT NULL,
    byte_size integer NOT NULL CHECK (byte_size BETWEEN 0 AND 20971520),
    facts_count integer NOT NULL CHECK (facts_count >= 0),
    poison_count integer NOT NULL CHECK (poison_count >= 0),
    excluded_count integer NOT NULL CHECK (excluded_count >= 0),
    outcome_digest text COLLATE "C" NOT NULL,
    PRIMARY KEY (revision, chunk_no),
    CHECK (facts_count + poison_count + excluded_count BETWEEN 1 AND 200)
);

CREATE FUNCTION public.repo_sync_lock_extract_chunk(p_context jsonb)
RETURNS TABLE (revision bigint, project_id bigint, org_id uuid, installation_id bigint,
               repository_id bigint, git_ref text, deletion_epoch bigint, generation text,
               head_sha public.repo_git_sha, extractor_version integer,
               inventory_digest text, chunk_no integer)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    args jsonb := p_context->'args';
    requested_revision text := args->>'revision';
    requested_chunk text := args->>'chunk_no';
    requested_digest text := args->>'inventory_digest';
    run public.repo_sync_runs%ROWTYPE;
    previous_org text := coalesce(current_setting('bind.org_id', true), '');
    previous_project text := coalesce(current_setting('bind.project_id', true), '');
BEGIN
    -- The claim and the enqueue receipt must be visible before this transaction.
    IF pg_current_xact_id_if_assigned() IS NOT NULL THEN
        RAISE EXCEPTION 'repo.sync extract requires a fresh transaction' USING ERRCODE = '25001';
    END IF;
    IF requested_revision IS NULL OR requested_revision COLLATE "C" !~ '^[1-9][0-9]{0,18}$'
       OR NOT pg_input_is_valid(requested_revision, 'bigint')
       OR requested_chunk IS NULL OR requested_chunk COLLATE "C" !~ '^[1-9][0-9]{0,4}$'
       OR requested_digest IS NULL OR requested_digest COLLATE "C" !~ '^[0-9a-f]{64}$' THEN
        RAISE EXCEPTION 'invalid repo.sync extract args' USING ERRCODE = '22023';
    END IF;
    IF args IS DISTINCT FROM jsonb_build_object('phase', 'extract', 'revision', requested_revision::bigint,
        'inventory_digest', requested_digest, 'chunk_no', requested_chunk::integer) THEN
        RAISE EXCEPTION 'invalid repo.sync extract args' USING ERRCODE = '22023';
    END IF;

    SELECT admitted.* INTO run
    FROM mesh_jobs.receipts AS receipt
    JOIN public.repo_sync_runs AS admitted ON admitted.revision = requested_revision::bigint
    WHERE receipt.namespace = 'bind-github'
        AND receipt.request_key = 'repo.sync.extract.v1/' || requested_revision || '/' || requested_chunk
        AND receipt.receipt->>'id' = p_context->>'id'
        AND receipt.receipt->>'effect_key' = p_context->>'effect_key'
        AND receipt.receipt->'inserted' = 'true'::jsonb
        AND receipt.receipt->'conflict' = 'false'::jsonb;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'repo.sync extract requires the committed enqueue receipt' USING ERRCODE = '42501';
    END IF;

    PERFORM set_config('bind.org_id', run.org_id::text, true),
            set_config('bind.project_id', run.project_id::text, true);
    IF NOT public.repo_sync_lock_revision(run.revision, true)
       OR NOT EXISTS (SELECT FROM public.repo_sync_runs AS current_run
           WHERE current_run.revision = run.revision AND current_run.state = 'active') THEN
        RAISE EXCEPTION 'repo.sync extract revision is no longer current and active' USING ERRCODE = '55000';
    END IF;
    IF NOT EXISTS (SELECT FROM public.repo_sync_inventory_seals AS seal
        WHERE seal.revision = run.revision AND seal.inventory_digest = requested_digest COLLATE "C"
            AND requested_chunk::integer BETWEEN 1 AND seal.chunk_count) THEN
        RAISE EXCEPTION 'repo.sync extract requires an exact sealed chunk' USING ERRCODE = '55000';
    END IF;

    IF NOT public.lock_repo_sync_index_attempt(p_context) OR NOT EXISTS (
        SELECT FROM mesh_jobs.jobs AS job
        WHERE job.namespace = 'bind-github' AND job.id = (p_context->>'id')::uuid
            AND p_context = jsonb_build_object(
                'id', job.id, 'effect_key', mesh_jobs.effect_key(job), 'worker', job.worker,
                'version', job.version, 'args', job.args, 'attempt', job.attempt,
                'max_attempts', job.max_attempts, 'queue', job.queue, 'metadata', job.metadata,
                'tags', job.tags, 'scheduled_at_ms', job.scheduled_at_ms)
    ) THEN
        RAISE EXCEPTION 'repo.sync extract requires the original live Jobs claim' USING ERRCODE = '42501';
    END IF;

    RETURN QUERY SELECT run.revision, run.project_id, run.org_id, run.installation_id,
        run.repo_id, run.git_ref, run.deletion_epoch, run.generation, run.head_sha, run.extractor_version,
        requested_digest, requested_chunk::integer;
    PERFORM set_config('bind.org_id', previous_org, true),
            set_config('bind.project_id', previous_project, true);
END;
$$;

CREATE FUNCTION public.repo_sync_finish_extract_chunk(p_context jsonb)
RETURNS SETOF public.repo_sync_extract_receipts
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    scope record;
    proof public.repo_sync_extract_receipts%ROWTYPE;
    stored public.repo_sync_extract_receipts%ROWTYPE;
    file_count bigint;
    previous_project text := coalesce(current_setting('bind.project_id', true), '');
BEGIN
    SELECT * INTO STRICT scope FROM public.repo_sync_lock_extract_chunk(p_context);
    PERFORM set_config('bind.project_id', scope.project_id::text, true);
    proof.revision := scope.revision;
    proof.chunk_no := scope.chunk_no;
    proof.inventory_digest := scope.inventory_digest;
    proof.job_id := p_context->>'id';
    proof.effect_key := p_context->>'effect_key';

    SELECT count(*), sum(entry.byte_size),
        count(*) FILTER (WHERE blob.status = 'facts'),
        count(*) FILTER (WHERE blob.status = 'poison'),
        count(*) FILTER (WHERE blob.status = 'excluded'),
        encode(sha256(convert_to(string_agg(entry.ordinal || ':' || blob.status || chr(10),
            '' ORDER BY entry.ordinal), 'UTF8')), 'hex')
    INTO file_count, proof.byte_size, proof.facts_count, proof.poison_count, proof.excluded_count, proof.outcome_digest
    FROM public.repo_sync_inventory_entries AS entry
    LEFT JOIN public.index_blob_facts AS blob
        ON (blob.project_id, blob.repo_id, blob.blob_sha, blob.extractor_version) =
            (scope.project_id, scope.repository_id, entry.blob_sha, scope.extractor_version)
        AND blob.language = CASE substring(entry.path FROM '[.]([^.]*)$')
            WHEN 'mts' THEN 'ts' WHEN 'cts' THEN 'ts'
            WHEN 'mjs' THEN 'js' WHEN 'cjs' THEN 'js'
            ELSE substring(entry.path FROM '[.]([^.]*)$')
        END
        AND (blob.status <> 'facts' OR (
            blob.facts->>'language' = blob.language AND jsonb_typeof(blob.facts->'calls') = 'array'
            AND blob.facts->'extractor_version' = to_jsonb(CASE
                WHEN blob.language = 'swift' THEN scope.extractor_version ELSE 1 END)))
    WHERE entry.revision = scope.revision AND entry.chunk_no = scope.chunk_no AND entry.kind = 'source';

    IF file_count NOT BETWEEN 1 AND 200 OR proof.byte_size NOT BETWEEN 0 AND 20971520
       OR proof.facts_count + proof.poison_count + proof.excluded_count <> file_count THEN
        RAISE EXCEPTION 'repo.sync extract requires complete sealed chunk outcomes' USING ERRCODE = '23514';
    END IF;
    INSERT INTO public.repo_sync_extract_receipts SELECT proof.*
        ON CONFLICT (revision, chunk_no) DO NOTHING;
    SELECT * INTO STRICT stored FROM public.repo_sync_extract_receipts
        WHERE revision = scope.revision AND chunk_no = scope.chunk_no;
    IF stored IS DISTINCT FROM proof THEN
        RAISE EXCEPTION 'repo.sync extract replay conflicts with the stored receipt' USING ERRCODE = '23514';
    END IF;
    PERFORM set_config('bind.project_id', previous_project, true);
    IF NOT public.lock_repo_sync_index_attempt(p_context) THEN
        RAISE EXCEPTION 'repo.sync extract lease expired before commit' USING ERRCODE = '42501';
    END IF;
    RETURN NEXT stored;
END;
$$;

CREATE FUNCTION public.repo_sync_read_extract_receipt(p_revision bigint, p_digest text, p_chunk integer)
RETURNS SETOF public.repo_sync_extract_receipts
LANGUAGE sql VOLATILE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT receipt.* FROM public.repo_sync_read_inventory(p_revision) AS seal
    JOIN public.repo_sync_extract_receipts AS receipt USING (revision, inventory_digest)
    WHERE seal.inventory_digest = p_digest COLLATE "C" AND receipt.chunk_no = p_chunk
$$;

REVOKE ALL ON public.repo_sync_extract_receipts FROM PUBLIC, bind_worker;
REVOKE ALL ON FUNCTION public.repo_sync_lock_extract_chunk(jsonb),
    public.repo_sync_finish_extract_chunk(jsonb), public.repo_sync_read_extract_receipt(bigint, text, integer)
    FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.repo_sync_lock_extract_chunk(jsonb),
    public.repo_sync_finish_extract_chunk(jsonb), public.repo_sync_read_extract_receipt(bigint, text, integer)
    TO bind_worker;
