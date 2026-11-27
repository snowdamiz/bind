CREATE TABLE public.repo_sync_inventory_checkpoints (
    revision bigint PRIMARY KEY REFERENCES public.repo_sync_runs ON DELETE CASCADE,
    root_sha public.repo_git_sha NOT NULL,
    next_step integer NOT NULL CHECK (next_step >= 0),
    directory_count integer NOT NULL CHECK (directory_count BETWEEN 0 AND 100000),
    directories_read integer NOT NULL CHECK (directories_read BETWEEN 0 AND directory_count + 1),
    leaf_count integer NOT NULL CHECK (leaf_count BETWEEN 0 AND 50000),
    coverage_offset integer NOT NULL CHECK (coverage_offset BETWEEN 0 AND leaf_count),
    retained_bytes bigint NOT NULL CHECK (retained_bytes BETWEEN 0 AND 2147483648),
    sealed boolean NOT NULL CHECK (NOT sealed OR (directories_read > directory_count AND coverage_offset = leaf_count))
);

CREATE TABLE public.repo_sync_inventory_steps (
    revision bigint NOT NULL REFERENCES public.repo_sync_inventory_checkpoints ON DELETE CASCADE,
    step integer NOT NULL,
    job_id uuid NOT NULL UNIQUE,
    change_digest bytea,
    PRIMARY KEY (revision, step)
);

CREATE TABLE public.repo_sync_inventory_tree_nodes (
    revision bigint NOT NULL REFERENCES public.repo_sync_inventory_checkpoints ON DELETE CASCADE,
    path_hash bytea NOT NULL,
    path text COLLATE "C" NOT NULL,
    sha public.repo_git_sha NOT NULL,
    byte_size bigint CHECK (byte_size >= 0),
    directory_no integer,
    leaf_offset integer,
    PRIMARY KEY (revision, path_hash),
    CHECK (directory_no IS NULL OR (byte_size IS NULL AND leaf_offset IS NULL))
);

CREATE UNIQUE INDEX repo_sync_inventory_tree_directory_no
    ON public.repo_sync_inventory_tree_nodes (revision, directory_no) WHERE directory_no IS NOT NULL;
CREATE UNIQUE INDEX repo_sync_inventory_tree_leaf_offset
    ON public.repo_sync_inventory_tree_nodes (revision, leaf_offset) WHERE leaf_offset IS NOT NULL;

CREATE TABLE public.repo_sync_inventory_slices (
    revision bigint NOT NULL REFERENCES public.repo_sync_inventory_checkpoints ON DELETE CASCADE,
    start_offset integer NOT NULL,
    entry_count integer NOT NULL CHECK (entry_count BETWEEN 1 AND 200),
    retained_bytes integer NOT NULL CHECK (retained_bytes BETWEEN 0 AND 20971520),
    canonical_rows text NOT NULL,
    digest bytea NOT NULL,
    PRIMARY KEY (revision, start_offset)
);

CREATE FUNCTION public.repo_sync_inventory_claim_json(p_context text) RETURNS jsonb
LANGUAGE plpgsql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF (p_context IS JSON OBJECT WITH UNIQUE KEYS) IS DISTINCT FROM true THEN
        RAISE EXCEPTION 'invalid or ambiguous repo.sync inventory claim' USING ERRCODE = '22023';
    END IF;
    RETURN p_context::jsonb;
END;
$$;

CREATE FUNCTION public.repo_sync_inventory_step_args(p_context jsonb)
RETURNS TABLE (revision bigint, step integer, request_key text)
LANGUAGE plpgsql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    args jsonb := p_context->'args';
    rev text := args->>'revision';
    unit text := args->>'step';
BEGIN
    IF jsonb_typeof(args->'revision') IS DISTINCT FROM 'number'
       OR rev COLLATE "C" !~ '^[1-9][0-9]*$'
       OR NOT pg_input_is_valid(rev, 'bigint') THEN
        RAISE EXCEPTION 'invalid repo.sync inventory args' USING ERRCODE = '22023';
    END IF;
    IF args ? 'step' THEN
        IF jsonb_typeof(args->'step') IS DISTINCT FROM 'number'
           OR unit COLLATE "C" !~ '^[1-9][0-9]*$'
           OR NOT pg_input_is_valid(unit, 'integer')
           OR args IS DISTINCT FROM jsonb_build_object('phase', 'inventory', 'revision', rev::bigint,
                                                       'step', unit::integer) THEN
            RAISE EXCEPTION 'invalid repo.sync inventory args' USING ERRCODE = '22023';
        END IF;
        RETURN QUERY SELECT rev::bigint, unit::integer, 'repo.sync.inventory.step.v1/' || rev || '/' || unit;
    ELSE
        IF args IS DISTINCT FROM jsonb_build_object('phase', 'inventory', 'revision', rev::bigint) THEN
            RAISE EXCEPTION 'invalid repo.sync inventory args' USING ERRCODE = '22023';
        END IF;
        RETURN QUERY SELECT rev::bigint, 0, 'repo.sync.inventory.v1/' || rev;
    END IF;
END;
$$;

CREATE FUNCTION public.repo_sync_lock_inventory_checkpoint_claim(p_context jsonb, p_revision bigint)
RETURNS integer
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    claim record;
BEGIN
    IF NOT public.repo_sync_lock_revision(p_revision, true)
       OR NOT EXISTS (SELECT FROM public.repo_sync_runs WHERE revision = p_revision AND state = 'active') THEN
        RAISE EXCEPTION 'repo.sync inventory revision is no longer current and active' USING ERRCODE = '55000';
    END IF;
    SELECT * INTO STRICT claim FROM public.repo_sync_inventory_step_args(p_context);
    IF claim.revision <> p_revision OR NOT EXISTS (
        SELECT FROM mesh_jobs.receipts AS receipt
        WHERE receipt.namespace = 'bind-github' AND receipt.request_key = claim.request_key
            AND receipt.receipt->>'id' = p_context->>'id'
            AND receipt.receipt->>'effect_key' = p_context->>'effect_key'
            AND receipt.receipt->'inserted' = 'true'::jsonb AND receipt.receipt->'conflict' = 'false'::jsonb
    ) OR (claim.step > 0 AND NOT EXISTS (
        SELECT FROM public.repo_sync_inventory_steps AS admitted
        WHERE (admitted.revision, admitted.step) = (p_revision, claim.step)
            AND admitted.job_id::text = p_context->>'id'
    )) THEN
        RAISE EXCEPTION 'repo.sync inventory requires the intended Jobs phase' USING ERRCODE = '42501';
    END IF;

    IF NOT public.lock_repo_sync_index_attempt(p_context) THEN
        RAISE EXCEPTION 'repo.sync inventory phase no longer owns its lease' USING ERRCODE = '42501';
    END IF;
    IF NOT EXISTS (
        SELECT FROM mesh_jobs.jobs AS job
        WHERE job.namespace = 'bind-github' AND job.id = (p_context->>'id')::uuid
            AND to_jsonb(job.max_attempts) = p_context->'max_attempts'
            AND job.tags = p_context->'tags'
            AND p_context - ARRAY['id', 'effect_key', 'worker', 'version', 'queue', 'args',
                 'attempt', 'max_attempts', 'metadata', 'tags', 'scheduled_at_ms'] = '{}'::jsonb
    ) THEN
        RAISE EXCEPTION 'repo.sync inventory scope requires the original live Jobs claim' USING ERRCODE = '42501';
    END IF;
    RETURN claim.step;
END;
$$;

-- Keep legacy callers on the original phase. The private seal implementation
-- can also use the admitted current checkpoint step under the same fence.
ALTER FUNCTION public.repo_sync_lock_inventory_phase(jsonb, bigint) RENAME TO repo_sync_lock_inventory_phase_legacy;
ALTER FUNCTION public.repo_sync_record_inventory_page(jsonb, bigint, jsonb) RENAME TO repo_sync_record_inventory_page_legacy;
ALTER FUNCTION public.repo_sync_seal_inventory(jsonb, bigint, integer, text) RENAME TO repo_sync_seal_inventory_fenced;
REVOKE EXECUTE ON FUNCTION public.repo_sync_record_inventory_page_legacy(jsonb, bigint, jsonb),
    public.repo_sync_seal_inventory_fenced(jsonb, bigint, integer, text) FROM bind_worker;

CREATE FUNCTION public.repo_sync_lock_inventory_phase(p_context jsonb, p_revision bigint) RETURNS void
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    step integer;
BEGIN
    IF (p_context->'args') ? 'step' THEN
        step := public.repo_sync_lock_inventory_checkpoint_claim(p_context, p_revision);
    ELSE
        PERFORM public.repo_sync_lock_inventory_phase_legacy(p_context, p_revision);
        step := 0;
    END IF;
    IF step <> coalesce((SELECT next_step FROM public.repo_sync_inventory_checkpoints
        WHERE revision = p_revision), 0) THEN
        RAISE EXCEPTION 'repo.sync inventory step is no longer current' USING ERRCODE = '55000';
    END IF;
END;
$$;

CREATE FUNCTION public.repo_sync_record_inventory_page(p_context jsonb, p_revision bigint, p_page jsonb)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    PERFORM public.repo_sync_lock_inventory_phase(p_context, p_revision);
    IF EXISTS (SELECT FROM public.repo_sync_inventory_checkpoints WHERE revision = p_revision) THEN
        RAISE EXCEPTION 'repo.sync inventory requires a checkpoint page' USING ERRCODE = '55000';
    END IF;
    PERFORM public.repo_sync_record_inventory_page_legacy(p_context, p_revision, p_page);
END;
$$;

CREATE FUNCTION public.repo_sync_seal_inventory(
    p_context jsonb, p_revision bigint, p_expected_count integer, p_expected_coverage text
) RETURNS SETOF public.repo_sync_inventory_result
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    PERFORM public.repo_sync_lock_inventory_phase(p_context, p_revision);
    IF EXISTS (SELECT FROM public.repo_sync_inventory_checkpoints WHERE revision = p_revision) THEN
        RAISE EXCEPTION 'repo.sync inventory requires a checkpoint seal' USING ERRCODE = '55000';
    END IF;
    RETURN QUERY SELECT * FROM public.repo_sync_seal_inventory_fenced(
        p_context, p_revision, p_expected_count, p_expected_coverage);
END;
$$;

CREATE FUNCTION public.repo_sync_read_inventory_checkpoint(p_context text)
RETURNS TABLE (revision bigint, project_id bigint, org_id uuid, installation_id bigint,
               repository_id bigint, git_ref text, deletion_epoch bigint, generation text,
               head_sha public.repo_git_sha, extractor_version integer,
               work text, root_sha text, directory_path text, directory_sha text,
               coverage_offset integer, leaves text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    context jsonb := public.repo_sync_inventory_claim_json(p_context);
    claim record;
    run public.repo_sync_runs%ROWTYPE;
    progress public.repo_sync_inventory_checkpoints%ROWTYPE;
    previous_org text := coalesce(current_setting('bind.org_id', true), '');
    previous_project text := coalesce(current_setting('bind.project_id', true), '');
BEGIN
    IF pg_current_xact_id_if_assigned() IS NOT NULL THEN
        RAISE EXCEPTION 'repo.sync inventory scope requires a fresh transaction' USING ERRCODE = '25001';
    END IF;
    SELECT * INTO STRICT claim FROM public.repo_sync_inventory_step_args(context);
    SELECT admitted.* INTO run
    FROM mesh_jobs.receipts AS receipt
    JOIN public.repo_sync_runs AS admitted ON admitted.revision = claim.revision
    WHERE receipt.namespace = 'bind-github' AND receipt.request_key = claim.request_key
        AND receipt.receipt->>'id' = context->>'id'
        AND receipt.receipt->>'effect_key' = context->>'effect_key';
    IF NOT FOUND THEN
        RAISE EXCEPTION 'repo.sync inventory scope requires the admitted Jobs phase' USING ERRCODE = '42501';
    END IF;

    PERFORM set_config('bind.org_id', run.org_id::text, true),
            set_config('bind.project_id', run.project_id::text, true);
    PERFORM public.repo_sync_lock_inventory_checkpoint_claim(context, run.revision);
    SELECT * INTO progress FROM public.repo_sync_inventory_checkpoints AS saved WHERE saved.revision = run.revision;

    root_sha := progress.root_sha;
    coverage_offset := progress.coverage_offset;
    IF claim.step < coalesce(progress.next_step, 0) THEN
        work := 'committed';
        root_sha := NULL;
        coverage_offset := NULL;
    ELSIF claim.step <> coalesce(progress.next_step, 0) OR progress.sealed THEN
        RAISE EXCEPTION 'repo.sync inventory step is no longer current' USING ERRCODE = '55000';
    ELSIF progress.revision IS NULL THEN
        work := 'root';
    ELSIF progress.directories_read <= progress.directory_count THEN
        work := 'directory';
        SELECT node.path, node.sha INTO STRICT directory_path, directory_sha
        FROM public.repo_sync_inventory_tree_nodes AS node
        WHERE node.revision = run.revision AND node.directory_no = progress.directories_read;
    ELSIF progress.coverage_offset < progress.leaf_count THEN
        work := 'coverage';
        SELECT jsonb_agg(jsonb_build_object('path', node.path, 'sha', node.sha, 'byte_size', node.byte_size)
                         ORDER BY node.leaf_offset)::text INTO leaves
        FROM (
            SELECT * FROM public.repo_sync_inventory_tree_nodes AS leaf
            WHERE leaf.revision = run.revision AND leaf.leaf_offset >= progress.coverage_offset
            ORDER BY leaf.leaf_offset LIMIT 200
        ) AS node;
    ELSE
        work := 'seal';
    END IF;

    PERFORM set_config('bind.org_id', previous_org, true),
            set_config('bind.project_id', previous_project, true);
    RETURN QUERY SELECT run.revision, run.project_id, run.org_id, run.installation_id,
        run.repo_id, run.git_ref, run.deletion_epoch, run.generation, run.head_sha, run.extractor_version,
        work, root_sha, directory_path, directory_sha, coverage_offset, leaves;
END;
$$;

-- Use the pin's enqueue function and namespace admissions fence from inside
-- this transaction so every SQL caller commits a checkpoint with its successor.
CREATE FUNCTION public.repo_sync_enqueue_inventory_step(p_revision bigint, p_step integer)
RETURNS uuid LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    key text := 'repo.sync.inventory.step.v1/' || p_revision || '/' || p_step;
    spec jsonb := jsonb_build_object(
        'worker', 'repo.sync', 'version', 1, 'queue', 'github',
        'args', jsonb_build_object('phase', 'inventory', 'revision', p_revision, 'step', p_step),
        'metadata', '{}'::jsonb, 'tags', '[]'::jsonb, 'unique', 'null'::jsonb,
        'suspended', false, 'priority', 0, 'max_attempts', 20, 'timeout_ms', 60000,
        'backoff_base_ms', 1000, 'backoff_max_ms', 3600000);
    receipt jsonb;
    previous_wakeups text := coalesce(current_setting('mesh_jobs.publish_wakeups', true), '');
BEGIN
    INSERT INTO mesh_jobs.admissions AS admissions (namespace) VALUES ('bind-github')
    ON CONFLICT (namespace) DO UPDATE SET fence = NOT admissions.fence;
    IF EXISTS (SELECT FROM mesh_jobs.receipts WHERE namespace = 'bind-github' AND request_key = key) THEN
        RAISE EXCEPTION 'repo.sync inventory continuation receipt already exists' USING ERRCODE = '23514';
    END IF;

    PERFORM set_config('mesh_jobs.publish_wakeups', 'on', true);
    receipt := mesh_jobs.enqueue('bind-github', spec, key, encode(sha256(convert_to(spec::text, 'UTF8')), 'hex'));
    PERFORM set_config('mesh_jobs.publish_wakeups', previous_wakeups, true);
    IF receipt->'inserted' IS DISTINCT FROM 'true'::jsonb OR receipt->'conflict' IS DISTINCT FROM 'false'::jsonb
       OR receipt->>'effect_key' IS DISTINCT FROM ((receipt->>'id') || '/1') THEN
        RAISE EXCEPTION 'invalid repo.sync inventory continuation receipt' USING ERRCODE = '23514';
    END IF;
    RETURN (receipt->>'id')::uuid;
END;
$$;

CREATE FUNCTION public.repo_sync_insert_inventory_tree_nodes(
    p_revision bigint, p_parent text, p_entries jsonb, p_directory_count integer, p_leaf_count integer
) RETURNS TABLE (directories integer, leaves integer)
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    prefix text := CASE WHEN p_parent = '' THEN '' ELSE p_parent || '/' END;
BEGIN
    IF jsonb_typeof(p_entries) IS DISTINCT FROM 'array' OR jsonb_array_length(p_entries) > 150000 THEN
        RAISE EXCEPTION 'invalid repo.sync inventory tree listing' USING ERRCODE = '22023';
    END IF;

    IF EXISTS (
        SELECT FROM jsonb_array_elements(p_entries) AS rows(item)
        WHERE jsonb_typeof(item->'path') IS DISTINCT FROM 'string'
           OR jsonb_typeof(item->'sha') IS DISTINCT FROM 'string'
           OR jsonb_typeof(item->'directory') IS DISTINCT FROM 'boolean'
           OR coalesce(jsonb_typeof(item->'byte_size'), '') NOT IN ('number', 'null')
           OR (jsonb_typeof(item->'byte_size') = 'number'
               AND ((item->>'byte_size') COLLATE "C" !~ '^(0|[1-9][0-9]*)$'
                    OR NOT pg_input_is_valid(item->>'byte_size', 'bigint') OR item->'directory' = 'true'))
           OR item - ARRAY['path', 'sha', 'directory', 'byte_size'] <> '{}'::jsonb
           OR (p_parent IS NULL AND item->'directory' = 'true')
           OR (p_parent IS NOT NULL AND (
                left(item->>'path', length(prefix)) COLLATE "C" <> prefix COLLATE "C"
                OR strpos(substr(item->>'path', length(prefix) + 1), '/') > 0
                OR length(item->>'path') <= length(prefix)))
    ) THEN
        RAISE EXCEPTION 'invalid repo.sync inventory tree node' USING ERRCODE = '22023';
    END IF;

    SELECT count(*) FILTER (WHERE directory), count(*) FILTER (WHERE NOT directory)
    INTO directories, leaves
    FROM jsonb_to_recordset(p_entries) AS node(directory boolean);
    IF p_directory_count + directories > 100000 OR p_leaf_count + leaves > 50000 THEN
        RAISE EXCEPTION 'repo.sync Git tree exceeds inventory bounds' USING ERRCODE = '23514';
    END IF;

    INSERT INTO public.repo_sync_inventory_tree_nodes (revision, path_hash, path, sha, byte_size, directory_no)
    SELECT p_revision, sha256(convert_to(node.path, 'UTF8')), node.path, node.sha, node.byte_size,
        CASE WHEN node.directory THEN p_directory_count +
            row_number() OVER (PARTITION BY node.directory ORDER BY convert_to(node.path, 'UTF8')) END
    FROM jsonb_to_recordset(p_entries) AS node(
        path public.repo_relative_path, sha public.repo_git_sha, byte_size bigint, directory boolean)
    WHERE public.repo_sync_inventory_path_kind(node.path) IS NOT NULL;
    RETURN NEXT;
END;
$$;

-- Assign stable offsets once, after the fallback walk has exhausted its
-- directory queue. Later attempts read only their bounded leaf window.
CREATE FUNCTION public.repo_sync_order_inventory_tree(p_revision bigint) RETURNS void
LANGUAGE sql SET search_path = pg_catalog, pg_temp AS $$
    UPDATE public.repo_sync_inventory_tree_nodes AS node SET leaf_offset = ordered.leaf_offset
    FROM (
        SELECT path_hash, row_number() OVER (ORDER BY convert_to(path, 'UTF8')) - 1 AS leaf_offset
        FROM public.repo_sync_inventory_tree_nodes
        WHERE revision = p_revision AND directory_no IS NULL
    ) AS ordered
    WHERE node.revision = p_revision AND node.path_hash = ordered.path_hash;
$$;

CREATE FUNCTION public.repo_sync_checkpoint_inventory_page(
    p_progress public.repo_sync_inventory_checkpoints, p_tree_key text, p_input jsonb
) RETURNS TABLE (entries integer, bytes bigint)
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    page jsonb := p_input->'entries';
    rows text;
    attempted_bytes bigint;
    matched integer;
    valid boolean;
BEGIN
    IF p_input - ARRAY['entries', 'coverage'] <> '{}'::jsonb
       OR jsonb_typeof(page) IS DISTINCT FROM 'array'
       OR jsonb_array_length(page) NOT BETWEEN 1 AND 200
       OR octet_length(page::text) > 2097152 THEN
        RAISE EXCEPTION 'repo.sync inventory page exceeds its bounds or is not an array' USING ERRCODE = '22023';
    END IF;
    entries := jsonb_array_length(page);
    SELECT count(node.path) FILTER (WHERE (input.item->>'path') COLLATE "C" = node.path),
        bool_and(CASE
            WHEN policy.kind IN ('ignored_directory', 'unsupported_path') THEN
                input.item = jsonb_build_object('path', node.path, 'reason', policy.kind)
            WHEN node.byte_size IS NULL THEN
                input.item = jsonb_build_object('path', node.path, 'reason', 'non_regular')
            WHEN node.byte_size > CASE WHEN policy.kind = 'source' THEN 524288 ELSE 1048576 END THEN
                input.item = jsonb_build_object('path', node.path, 'reason', 'file_too_large')
            ELSE input.item = jsonb_build_object('path', node.path, 'blob_sha', node.sha, 'byte_size', node.byte_size)
                OR (policy.kind = 'source' AND
                    input.item = jsonb_build_object('path', node.path, 'reason', 'line_too_long'))
        END),
        coalesce(sum(node.byte_size) FILTER (WHERE input.item ? 'blob_sha'), 0),
        coalesce(sum(node.byte_size) FILTER (WHERE input.item ? 'blob_sha' OR input.item->>'reason' = 'line_too_long'), 0),
        string_agg(encode(node.path_hash, 'hex') || ':' ||
            coalesce(input.item->>'reason', node.sha || ':' || node.byte_size::text) || chr(10), ''
            ORDER BY input.position)
    INTO matched, valid, bytes, attempted_bytes, rows
    FROM jsonb_array_elements(page) WITH ORDINALITY AS input(item, position)
    JOIN public.repo_sync_inventory_tree_nodes AS node
        ON node.revision = p_progress.revision AND node.leaf_offset = p_progress.coverage_offset + input.position - 1
    CROSS JOIN LATERAL (SELECT public.repo_sync_inventory_path_kind(node.path) AS kind) AS policy
    WHERE node.leaf_offset >= p_progress.coverage_offset AND node.leaf_offset < p_progress.coverage_offset + entries;

    IF matched <> entries OR valid IS DISTINCT FROM true OR attempted_bytes > 20971520
       OR p_progress.retained_bytes + bytes > 2147483648
       OR p_input->'coverage' IS DISTINCT FROM jsonb_build_object(
           'tree_key', p_tree_key, 'start', p_progress.coverage_offset,
           'entry_count', entries, 'total_bytes', bytes, 'rows', rows,
           'digest', encode(sha256(convert_to(rows, 'UTF8')), 'hex')) THEN
        RAISE EXCEPTION 'repo.sync inventory coverage does not match its tree window and page' USING ERRCODE = '23514';
    END IF;

    IF NOT EXISTS (SELECT FROM public.repo_sync_inventory_seals WHERE revision = p_progress.revision) THEN
        IF EXISTS (
            WITH incoming AS (
                SELECT blob_sha, min(byte_size) AS min_size, max(byte_size) AS max_size
                FROM jsonb_to_recordset(page) AS item(blob_sha public.repo_git_sha, byte_size integer)
                WHERE blob_sha IS NOT NULL GROUP BY blob_sha
            )
            SELECT FROM incoming
            WHERE incoming.min_size <> incoming.max_size OR incoming.min_size <> (
                SELECT old.byte_size FROM public.repo_sync_inventory_entries AS old
                WHERE old.revision = p_progress.revision AND old.blob_sha = incoming.blob_sha
                ORDER BY old.byte_size LIMIT 1)
        ) THEN
            RAISE EXCEPTION 'conflicting repo.sync inventory blob size' USING ERRCODE = '23514';
        END IF;
        INSERT INTO public.repo_sync_inventory_entries (revision, path_hash, path, blob_sha, byte_size, kind, reason)
        SELECT p_progress.revision, sha256(convert_to(item.path, 'UTF8')), item.path, item.blob_sha,
            item.byte_size, CASE WHEN item.reason IS NULL THEN public.repo_sync_inventory_path_kind(item.path) END,
            item.reason
        FROM jsonb_to_recordset(page) AS item(
            path public.repo_relative_path, blob_sha public.repo_git_sha, byte_size integer, reason text)
        ON CONFLICT (revision, path_hash) DO NOTHING;
    END IF;

    IF EXISTS (
        SELECT FROM jsonb_to_recordset(page) AS item(
            path public.repo_relative_path, blob_sha public.repo_git_sha, byte_size integer, reason text)
        LEFT JOIN public.repo_sync_inventory_entries AS old ON old.revision = p_progress.revision
            AND old.path_hash = sha256(convert_to(item.path, 'UTF8'))
        WHERE (old.path, old.blob_sha, old.byte_size, old.reason)
            IS DISTINCT FROM (item.path, item.blob_sha, item.byte_size, item.reason)
    ) THEN
        RAISE EXCEPTION 'conflicting repo.sync inventory path' USING ERRCODE = '23514';
    END IF;

    INSERT INTO public.repo_sync_inventory_slices (revision, start_offset, entry_count, retained_bytes, canonical_rows, digest)
    VALUES (p_progress.revision, p_progress.coverage_offset, entries, bytes, rows, sha256(convert_to(rows, 'UTF8')));
    RETURN NEXT;
END;
$$;

CREATE FUNCTION public.repo_sync_commit_inventory_checkpoint(
    p_context text, p_revision bigint, p_work text, p_input jsonb
) RETURNS SETOF public.repo_sync_inventory_result
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    context jsonb := public.repo_sync_inventory_claim_json(p_context);
    claim_step integer := public.repo_sync_lock_inventory_checkpoint_claim(context, p_revision);
    progress public.repo_sync_inventory_checkpoints%ROWTYPE;
    run public.repo_sync_runs%ROWTYPE;
    directory public.repo_sync_inventory_tree_nodes%ROWTYPE;
    job uuid := (context->>'id')::uuid;
    change bytea;
    found_step record;
    delta record;
    expected text;
    tree_key text;
    expected_count bigint;
    expected_bytes bigint;
    expected_coverage text;
    slices_valid boolean;
BEGIN
    SELECT * INTO progress FROM public.repo_sync_inventory_checkpoints WHERE revision = p_revision;
    IF p_work IS NULL OR p_work NOT IN ('root', 'directory', 'coverage', 'seal')
       OR jsonb_typeof(p_input) IS DISTINCT FROM 'object' THEN
        RAISE EXCEPTION 'invalid repo.sync inventory checkpoint input' USING ERRCODE = '22023';
    END IF;
    change := sha256(convert_to(jsonb_build_array(p_work, p_input)::text, 'UTF8'));
    IF claim_step < coalesce(progress.next_step, 0) THEN
        SELECT step.job_id, step.change_digest INTO found_step FROM public.repo_sync_inventory_steps AS step
        WHERE (step.revision, step.step) = (p_revision, claim_step);
        IF (found_step.job_id, found_step.change_digest) IS DISTINCT FROM (job, change) THEN
            RAISE EXCEPTION 'conflicting repo.sync inventory step replay' USING ERRCODE = '23514';
        END IF;
        IF p_work = 'seal' THEN
            RETURN QUERY SELECT * FROM public.repo_sync_inventory_result WHERE revision = p_revision;
        END IF;
        RETURN;
    END IF;

    expected := CASE
        WHEN progress.revision IS NULL THEN 'root'
        WHEN progress.directories_read <= progress.directory_count THEN 'directory'
        WHEN progress.coverage_offset < progress.leaf_count THEN 'coverage'
        ELSE 'seal'
    END;
    IF claim_step <> coalesce(progress.next_step, 0) OR progress.sealed OR p_work <> expected THEN
        RAISE EXCEPTION 'repo.sync inventory checkpoint is not the admitted next work' USING ERRCODE = '55000';
    END IF;
    SELECT * INTO STRICT run FROM public.repo_sync_runs WHERE revision = p_revision;

    CASE p_work
    WHEN 'root' THEN
        IF p_input - ARRAY['installation_id', 'repository_id', 'head_sha', 'root_sha', 'directory_count',
                             'truncated', 'entries'] <> '{}'::jsonb
           OR p_input->'installation_id' IS DISTINCT FROM to_jsonb(run.installation_id)
           OR p_input->'repository_id' IS DISTINCT FROM to_jsonb(run.repo_id)
           OR p_input->'head_sha' IS DISTINCT FROM to_jsonb(run.head_sha)
           OR jsonb_typeof(p_input->'root_sha') IS DISTINCT FROM 'string'
           OR jsonb_typeof(p_input->'directory_count') IS DISTINCT FROM 'number'
           OR (p_input->>'directory_count') COLLATE "C" !~ '^(0|[1-9][0-9]{0,5})$'
           OR (p_input->>'directory_count')::integer > 100000
           OR jsonb_typeof(p_input->'truncated') IS DISTINCT FROM 'boolean'
           OR (p_input->'truncated' = 'true' AND
               (p_input->'directory_count' <> '0' OR p_input->'entries' IS DISTINCT FROM '[]'::jsonb)) THEN
            RAISE EXCEPTION 'invalid repo.sync inventory root checkpoint' USING ERRCODE = '22023';
        END IF;
        progress.root_sha := p_input->>'root_sha';
        progress.directory_count := (p_input->>'directory_count')::integer;
        progress.directories_read := CASE WHEN p_input->'truncated' = 'true' THEN 0 ELSE progress.directory_count + 1 END;
        INSERT INTO public.repo_sync_inventory_checkpoints VALUES (
            p_revision, progress.root_sha, 0, progress.directory_count, progress.directories_read, 0, 0, 0, false);
        INSERT INTO public.repo_sync_inventory_steps (revision, step, job_id) VALUES (p_revision, 0, job);
        IF progress.directories_read = 0 THEN
            INSERT INTO public.repo_sync_inventory_tree_nodes (revision, path_hash, path, sha, directory_no)
            VALUES (p_revision, sha256(''::bytea), '', progress.root_sha, 0);
        END IF;
        SELECT * INTO STRICT delta FROM public.repo_sync_insert_inventory_tree_nodes(
            p_revision, NULL, p_input->'entries', progress.directory_count, 0);
        progress.leaf_count := delta.leaves;

    WHEN 'directory' THEN
        SELECT * INTO STRICT directory FROM public.repo_sync_inventory_tree_nodes
        WHERE revision = p_revision AND directory_no = progress.directories_read;
        IF p_input - ARRAY['installation_id', 'repository_id', 'head_sha', 'path', 'sha', 'entries'] <> '{}'::jsonb
           OR p_input->'installation_id' IS DISTINCT FROM to_jsonb(run.installation_id)
           OR p_input->'repository_id' IS DISTINCT FROM to_jsonb(run.repo_id)
           OR p_input->'head_sha' IS DISTINCT FROM to_jsonb(run.head_sha)
           OR p_input->'path' IS DISTINCT FROM to_jsonb(directory.path)
           OR p_input->'sha' IS DISTINCT FROM to_jsonb(directory.sha) THEN
            RAISE EXCEPTION 'repo.sync inventory directory does not match its cursor' USING ERRCODE = '23514';
        END IF;
        SELECT * INTO STRICT delta FROM public.repo_sync_insert_inventory_tree_nodes(
            p_revision, directory.path, p_input->'entries', progress.directory_count, progress.leaf_count);
        progress.directory_count := progress.directory_count + delta.directories;
        progress.directories_read := progress.directories_read + 1;
        progress.leaf_count := progress.leaf_count + delta.leaves;

    WHEN 'coverage' THEN
        tree_key := run.installation_id || '/' || run.repo_id || '/' || run.head_sha || '/' || progress.root_sha;
        SELECT * INTO STRICT delta FROM public.repo_sync_checkpoint_inventory_page(progress, tree_key, p_input);
        progress.coverage_offset := progress.coverage_offset + delta.entries;
        progress.retained_bytes := progress.retained_bytes + delta.bytes;

    WHEN 'seal' THEN
        IF p_input <> '{}'::jsonb THEN
            RAISE EXCEPTION 'invalid repo.sync inventory seal input' USING ERRCODE = '22023';
        END IF;
        SELECT coalesce(sum(slice.entry_count), 0), coalesce(sum(slice.retained_bytes), 0),
            encode(sha256(convert_to(coalesce(string_agg(slice.canonical_rows, '' ORDER BY slice.start_offset), ''),
                'UTF8')), 'hex'),
            coalesce(bool_and(slice.start_offset = coalesce(slice.previous_count, 0)
                AND slice.digest = sha256(convert_to(slice.canonical_rows, 'UTF8'))), true)
        INTO expected_count, expected_bytes, expected_coverage, slices_valid
        FROM (
            SELECT *, sum(entry_count) OVER (ORDER BY start_offset ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING)
                AS previous_count
            FROM public.repo_sync_inventory_slices WHERE revision = p_revision
        ) AS slice;
        IF NOT slices_valid OR (expected_count, expected_bytes)
            IS DISTINCT FROM (progress.leaf_count::bigint, progress.retained_bytes) THEN
            RAISE EXCEPTION 'repo.sync inventory checkpoint coverage is incomplete' USING ERRCODE = '23514';
        END IF;
        RETURN QUERY SELECT * FROM public.repo_sync_seal_inventory_fenced(
            context, p_revision, progress.leaf_count, expected_coverage);
        progress.sealed := true;
    END CASE;

    IF p_work IN ('root', 'directory') AND progress.directories_read > progress.directory_count THEN
        PERFORM public.repo_sync_order_inventory_tree(p_revision);
    END IF;
    UPDATE public.repo_sync_inventory_steps SET change_digest = change
        WHERE (revision, step) = (p_revision, claim_step);
    IF p_work <> 'seal' THEN
        INSERT INTO public.repo_sync_inventory_steps (revision, step, job_id)
        VALUES (p_revision, claim_step + 1, public.repo_sync_enqueue_inventory_step(p_revision, claim_step + 1));
    END IF;

    UPDATE public.repo_sync_inventory_checkpoints SET
        next_step = claim_step + 1, directory_count = progress.directory_count, directories_read = progress.directories_read,
        leaf_count = progress.leaf_count, coverage_offset = coalesce(progress.coverage_offset, 0),
        retained_bytes = coalesce(progress.retained_bytes, 0), sealed = coalesce(progress.sealed, false)
    WHERE revision = p_revision;

    IF NOT public.lock_repo_sync_index_attempt(context) THEN
        RAISE EXCEPTION 'repo.sync inventory phase no longer owns its lease' USING ERRCODE = '42501';
    END IF;
END;
$$;

REVOKE ALL ON public.repo_sync_inventory_checkpoints, public.repo_sync_inventory_steps,
    public.repo_sync_inventory_tree_nodes, public.repo_sync_inventory_slices FROM PUBLIC, bind_worker;
REVOKE ALL ON FUNCTION
    public.repo_sync_inventory_claim_json(text),
    public.repo_sync_inventory_step_args(jsonb),
    public.repo_sync_lock_inventory_checkpoint_claim(jsonb, bigint),
    public.repo_sync_lock_inventory_phase(jsonb, bigint),
    public.repo_sync_enqueue_inventory_step(bigint, integer),
    public.repo_sync_insert_inventory_tree_nodes(bigint, text, jsonb, integer, integer),
    public.repo_sync_order_inventory_tree(bigint),
    public.repo_sync_checkpoint_inventory_page(public.repo_sync_inventory_checkpoints, text, jsonb),
    public.repo_sync_record_inventory_page(jsonb, bigint, jsonb),
    public.repo_sync_seal_inventory(jsonb, bigint, integer, text),
    public.repo_sync_read_inventory_checkpoint(text),
    public.repo_sync_commit_inventory_checkpoint(text, bigint, text, jsonb)
    FROM PUBLIC, bind_worker;
GRANT EXECUTE ON FUNCTION
    public.repo_sync_record_inventory_page(jsonb, bigint, jsonb),
    public.repo_sync_seal_inventory(jsonb, bigint, integer, text),
    public.repo_sync_read_inventory_checkpoint(text),
    public.repo_sync_commit_inventory_checkpoint(text, bigint, text, jsonb)
    TO bind_worker;
