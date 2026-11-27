CREATE TABLE public.repo_sync_inventory_entries (
    revision bigint NOT NULL REFERENCES public.repo_sync_runs ON DELETE CASCADE,
    -- A fixed-width key accommodates paths longer than a B-tree index entry.
    path_hash bytea NOT NULL,
    path public.repo_relative_path NOT NULL,
    blob_sha public.repo_git_sha,
    byte_size integer CHECK (byte_size >= 0),
    kind text CHECK (kind IN ('source', 'context')),
    reason text CHECK (reason IN
        ('ignored_directory', 'unsupported_path', 'non_regular', 'file_too_large', 'line_too_long')),
    ordinal integer CHECK (ordinal > 0),
    chunk_no integer CHECK (chunk_no IS NULL OR
        (chunk_no > 0 AND ordinal IS NOT NULL AND kind IS NOT DISTINCT FROM 'source')),
    PRIMARY KEY (revision, path_hash),
    UNIQUE (revision, ordinal),
    CHECK ((reason IS NULL) = (blob_sha IS NOT NULL)),
    CHECK ((reason IS NULL) = (byte_size IS NOT NULL)),
    CHECK ((reason IS NULL) = (kind IS NOT NULL))
);

CREATE INDEX repo_sync_inventory_entries_chunk
    ON public.repo_sync_inventory_entries (revision, chunk_no, ordinal) WHERE chunk_no IS NOT NULL;

CREATE INDEX repo_sync_inventory_entries_blob_size
    ON public.repo_sync_inventory_entries (revision, blob_sha, byte_size) WHERE blob_sha IS NOT NULL;

CREATE TABLE public.repo_sync_inventory_seals (
    revision bigint PRIMARY KEY REFERENCES public.repo_sync_runs ON DELETE CASCADE,
    coverage_digest text COLLATE "C" NOT NULL,
    inventory_digest text COLLATE "C" NOT NULL,
    entry_count integer NOT NULL,
    total_bytes bigint NOT NULL,
    chunk_count integer NOT NULL
);

CREATE VIEW public.repo_sync_inventory_result AS
SELECT seal.revision, run.head_sha, run.extractor_version, seal.coverage_digest,
       seal.inventory_digest, seal.entry_count, seal.total_bytes, seal.chunk_count
FROM public.repo_sync_inventory_seals AS seal
JOIN public.repo_sync_runs AS run USING (revision);

CREATE FUNCTION public.repo_sync_lock_inventory_phase(p_context jsonb, p_revision bigint) RETURNS void
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF NOT public.repo_sync_lock_revision(p_revision, true)
       OR NOT EXISTS (SELECT FROM public.repo_sync_runs WHERE revision = p_revision AND state = 'active')
    THEN
        RAISE EXCEPTION 'repo.sync inventory revision is no longer current and active' USING ERRCODE = '55000';
    END IF;

    IF p_context->'args' IS DISTINCT FROM jsonb_build_object('phase', 'inventory', 'revision', p_revision)
       OR NOT EXISTS (
            SELECT FROM mesh_jobs.receipts AS receipt
            WHERE receipt.namespace = 'bind-github'
                AND receipt.request_key = 'repo.sync.inventory.v1/' || p_revision::text
                AND receipt.receipt->>'id' = p_context->>'id'
                AND receipt.receipt->>'effect_key' = p_context->>'effect_key'
       ) THEN
        RAISE EXCEPTION 'repo.sync inventory requires the intended Jobs phase' USING ERRCODE = '42501';
    END IF;
    IF NOT public.lock_repo_sync_index_attempt(p_context) THEN
        RAISE EXCEPTION 'repo.sync inventory phase no longer owns its lease' USING ERRCODE = '42501';
    END IF;
END;
$$;

-- Paths use the checkout's byte limits. Classification follows the retained
-- source extensions, auxiliary names, and ignored directories in mesh-archive.
CREATE FUNCTION public.repo_sync_inventory_path_kind(p_path public.repo_relative_path) RETURNS text
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    parts text[] := string_to_array(p_path, '/');
    leaf text := parts[cardinality(parts)];
BEGIN
    IF p_path IS NULL OR octet_length(convert_to(p_path, 'UTF8')) > 4096
       OR substring(convert_to(p_path, 'UTF8') FROM 2 FOR 1) = decode('3a', 'hex')
       OR cardinality(parts) > 64 OR EXISTS (
           SELECT FROM unnest(parts) AS component WHERE octet_length(convert_to(component, 'UTF8')) > 255
       ) THEN
        RAISE EXCEPTION 'invalid repo.sync inventory path' USING ERRCODE = '22023';
    END IF;
    IF EXISTS (
        SELECT FROM unnest(parts[1:cardinality(parts) - 1]) AS directory
        WHERE lower(directory COLLATE "C") IN
            ('node_modules', 'dist', 'build', '.build', 'pods', 'carthage', 'deriveddata', 'vendor')
    ) THEN RETURN 'ignored_directory'; END IF;
    IF leaf COLLATE "C" ~ '^.+\.(ts|tsx|mts|cts|js|jsx|mjs|cjs|swift)$' THEN RETURN 'source'; END IF;
    IF leaf COLLATE "C" IN ('package.json', 'tsconfig.json', 'pnpm-workspace.yaml', 'Package.swift', 'bind.yaml')
       OR lower(split_part(leaf, '.', 1) COLLATE "C") = 'readme'
    THEN RETURN 'context'; END IF;
    RETURN 'unsupported_path';
END;
$$;

CREATE FUNCTION public.repo_sync_record_inventory_page(p_context jsonb, p_revision bigint, p_page jsonb)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    sealed boolean;
    item jsonb;
    path public.repo_relative_path;
    item_hash bytea;
    kind text;
    blob public.repo_git_sha;
    bytes integer;
    reason text;
    previous public.repo_sync_inventory_entries%ROWTYPE;
BEGIN
    PERFORM public.repo_sync_lock_inventory_phase(p_context, p_revision);
    IF jsonb_typeof(p_page) IS DISTINCT FROM 'array' OR jsonb_array_length(p_page) > 200
       OR octet_length(p_page::text) > 2097152 THEN
        RAISE EXCEPTION 'repo.sync inventory page exceeds its bounds or is not an array' USING ERRCODE = '22023';
    END IF;
    sealed := EXISTS (SELECT FROM public.repo_sync_inventory_seals WHERE revision = p_revision);

    FOR item IN SELECT value FROM jsonb_array_elements(p_page) LOOP
        IF jsonb_typeof(item) IS DISTINCT FROM 'object'
           OR jsonb_typeof(item->'path') IS DISTINCT FROM 'string' THEN
            RAISE EXCEPTION 'invalid repo.sync inventory entry' USING ERRCODE = '22023';
        END IF;
        path := item->>'path';
        kind := public.repo_sync_inventory_path_kind(path);
        item_hash := sha256(convert_to(path, 'UTF8'));
        IF item ? 'reason' THEN
            reason := item->>'reason';
            IF item - ARRAY['path', 'reason'] <> '{}'::jsonb
               OR jsonb_typeof(item->'reason') IS DISTINCT FROM 'string'
               OR NOT (CASE
                   WHEN kind IN ('ignored_directory', 'unsupported_path') THEN reason = kind
                   ELSE reason IN ('non_regular', 'file_too_large')
                        OR (kind = 'source' AND reason = 'line_too_long')
               END) THEN
                RAISE EXCEPTION 'invalid repo.sync inventory exclusion' USING ERRCODE = '22023';
            END IF;
            kind := NULL;
            blob := NULL;
            bytes := NULL;
        ELSE
            IF item - ARRAY['path', 'blob_sha', 'byte_size'] <> '{}'::jsonb
               OR jsonb_typeof(item->'blob_sha') IS DISTINCT FROM 'string'
               OR jsonb_typeof(item->'byte_size') IS DISTINCT FROM 'number'
               OR (item->>'byte_size') COLLATE "C" !~ '^(0|[1-9][0-9]{0,6})$'
               OR kind NOT IN ('source', 'context') THEN
                RAISE EXCEPTION 'invalid repo.sync inventory file' USING ERRCODE = '22023';
            END IF;
            blob := item->>'blob_sha';
            bytes := (item->>'byte_size')::integer;
            reason := NULL;
            IF bytes > (CASE WHEN kind = 'source' THEN 524288 ELSE 1048576 END) THEN
                RAISE EXCEPTION 'repo.sync inventory file requires a size exclusion' USING ERRCODE = '22023';
            END IF;
        END IF;

        SELECT entry.* INTO previous FROM public.repo_sync_inventory_entries AS entry
        WHERE entry.revision = p_revision AND entry.path_hash = item_hash;
        IF FOUND THEN
            IF (previous.path, previous.blob_sha, previous.byte_size, previous.reason)
                IS DISTINCT FROM (path, blob, bytes, reason) THEN
                RAISE EXCEPTION 'conflicting repo.sync inventory path' USING ERRCODE = '23514';
            END IF;
        ELSE
            IF sealed THEN
                RAISE EXCEPTION 'repo.sync inventory is already sealed' USING ERRCODE = '55000';
            END IF;
            IF blob IS NOT NULL AND bytes <> (
                SELECT entry.byte_size FROM public.repo_sync_inventory_entries AS entry
                WHERE entry.revision = p_revision AND entry.blob_sha = blob
                ORDER BY entry.byte_size LIMIT 1
            ) THEN
                RAISE EXCEPTION 'conflicting repo.sync inventory blob size' USING ERRCODE = '23514';
            END IF;
            INSERT INTO public.repo_sync_inventory_entries (revision, path_hash, path, blob_sha, byte_size, kind, reason)
                VALUES (p_revision, item_hash, path, blob, bytes, kind, reason);
        END IF;
    END LOOP;

    IF EXISTS (SELECT FROM public.repo_sync_inventory_entries WHERE revision = p_revision
               HAVING count(*) > 50000 OR sum(byte_size) > 2147483648) THEN
        RAISE EXCEPTION 'repo.sync inventory exceeds checkout bounds' USING ERRCODE = '23514';
    END IF;
    IF NOT public.lock_repo_sync_index_attempt(p_context) THEN
        RAISE EXCEPTION 'repo.sync inventory phase no longer owns its lease' USING ERRCODE = '42501';
    END IF;
END;
$$;

CREATE FUNCTION public.repo_sync_seal_inventory(
    p_context jsonb, p_revision bigint, p_expected_count integer, p_expected_coverage text
) RETURNS SETOF public.repo_sync_inventory_result
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    sealed public.repo_sync_inventory_seals%ROWTYPE;
    run public.repo_sync_runs%ROWTYPE;
    entry_count integer;
    total_bytes bigint;
    coverage text;
    item record;
    planned_chunk integer := 0;
    chunk_files integer := 0;
    chunk_bytes integer := 0;
    chunk_start integer;
BEGIN
    PERFORM public.repo_sync_lock_inventory_phase(p_context, p_revision);
    IF p_expected_count IS NULL OR p_expected_count NOT BETWEEN 0 AND 50000
       OR p_expected_coverage IS NULL OR p_expected_coverage COLLATE "C" !~ '^[0-9a-f]{64}$' THEN
        RAISE EXCEPTION 'repo.sync inventory requires an expected count and coverage digest' USING ERRCODE = '22023';
    END IF;
    SELECT * INTO sealed FROM public.repo_sync_inventory_seals WHERE revision = p_revision;
    IF FOUND THEN
        IF (sealed.entry_count, sealed.coverage_digest) IS DISTINCT FROM (p_expected_count, p_expected_coverage) THEN
            RAISE EXCEPTION 'repo.sync inventory seal already has different coverage' USING ERRCODE = '23514';
        END IF;
    ELSE
        SELECT count(*), coalesce(sum(byte_size), 0), encode(sha256(convert_to(
            coalesce(string_agg(encode(path_hash, 'hex') || ':' ||
                coalesce(blob_sha || ':' || byte_size::text, reason) || chr(10), ''
                ORDER BY convert_to(path, 'UTF8')), ''), 'UTF8')), 'hex')
        INTO entry_count, total_bytes, coverage
        FROM public.repo_sync_inventory_entries WHERE revision = p_revision;
        IF (entry_count, coverage) IS DISTINCT FROM (p_expected_count, p_expected_coverage) THEN
            RAISE EXCEPTION 'repo.sync inventory does not match expected coverage' USING ERRCODE = '23514';
        END IF;

        UPDATE public.repo_sync_inventory_entries AS entry SET ordinal = ordered.ordinal
        FROM (
            SELECT path_hash, row_number() OVER (ORDER BY convert_to(path, 'UTF8')) AS ordinal
            FROM public.repo_sync_inventory_entries WHERE revision = p_revision
        ) AS ordered WHERE entry.revision = p_revision AND entry.path_hash = ordered.path_hash;

        FOR item IN SELECT ordinal, byte_size FROM public.repo_sync_inventory_entries
            WHERE revision = p_revision AND kind = 'source' ORDER BY ordinal
        LOOP
            IF chunk_files = 200 OR chunk_bytes + item.byte_size > 20971520 THEN
                UPDATE public.repo_sync_inventory_entries SET chunk_no = planned_chunk
                    WHERE revision = p_revision AND kind = 'source'
                        AND ordinal >= chunk_start AND ordinal < item.ordinal;
                chunk_files := 0;
                chunk_bytes := 0;
            END IF;
            IF chunk_files = 0 THEN
                planned_chunk := planned_chunk + 1;
                chunk_start := item.ordinal;
            END IF;
            chunk_files := chunk_files + 1;
            chunk_bytes := chunk_bytes + item.byte_size;
        END LOOP;
        IF chunk_files > 0 THEN
            UPDATE public.repo_sync_inventory_entries SET chunk_no = planned_chunk
                WHERE revision = p_revision AND kind = 'source' AND ordinal >= chunk_start;
        END IF;

        SELECT * INTO STRICT run FROM public.repo_sync_runs WHERE revision = p_revision;
        INSERT INTO public.repo_sync_inventory_seals
            (revision, coverage_digest, inventory_digest, entry_count, total_bytes, chunk_count)
        VALUES (p_revision, coverage, encode(sha256(convert_to(
            'bind-repo-sync-inventory-v1:' || p_revision::text || ':' || run.head_sha || ':' ||
            run.extractor_version::text || ':' || coverage, 'UTF8')), 'hex'), entry_count, total_bytes, planned_chunk);
    END IF;
    IF NOT public.lock_repo_sync_index_attempt(p_context) THEN
        RAISE EXCEPTION 'repo.sync inventory phase no longer owns its lease' USING ERRCODE = '42501';
    END IF;
    RETURN QUERY SELECT * FROM public.repo_sync_inventory_result WHERE revision = p_revision;
END;
$$;

CREATE FUNCTION public.repo_sync_read_inventory(p_revision bigint)
RETURNS SETOF public.repo_sync_inventory_result
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF public.repo_sync_lock_revision(p_revision, false) THEN
        RETURN QUERY SELECT result.* FROM public.repo_sync_inventory_result AS result
        JOIN public.repo_sync_runs AS run USING (revision)
        JOIN public.repo_sync_refs AS ref USING (project_id, repo_id, git_ref)
        WHERE result.revision = p_revision AND (
            (run.state = 'active' AND ref.current_revision = p_revision)
            OR (run.state = 'accepted' AND run.inventory_digest = result.inventory_digest));
    END IF;
END;
$$;

CREATE FUNCTION public.repo_sync_read_inventory_entries(
    p_revision bigint, p_digest text, p_after integer, p_chunk integer
) RETURNS TABLE (ordinal integer, path public.repo_relative_path, blob_sha public.repo_git_sha,
                 byte_size integer, kind text, reason text, chunk_no integer)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    seal public.repo_sync_inventory_result%ROWTYPE;
BEGIN
    SELECT * INTO seal FROM public.repo_sync_read_inventory(p_revision);
    IF NOT FOUND OR seal.inventory_digest IS DISTINCT FROM p_digest COLLATE "C" THEN
        RAISE EXCEPTION 'repo.sync inventory seal is unavailable or does not match' USING ERRCODE = '55000';
    END IF;
    IF p_after IS NULL OR p_after NOT BETWEEN 0 AND seal.entry_count
       OR (p_chunk IS NOT NULL AND (p_chunk NOT BETWEEN 1 AND seal.chunk_count OR p_after <> 0)) THEN
        RAISE EXCEPTION 'invalid repo.sync inventory cursor or chunk' USING ERRCODE = '22023';
    END IF;
    RETURN QUERY SELECT entry.ordinal, entry.path, entry.blob_sha, entry.byte_size,
                        entry.kind, entry.reason, entry.chunk_no
    FROM public.repo_sync_inventory_entries AS entry
    WHERE entry.revision = p_revision AND entry.ordinal > p_after
        AND (p_chunk IS NULL OR entry.chunk_no = p_chunk)
    ORDER BY entry.ordinal LIMIT 200;
END;
$$;

REVOKE ALL ON public.repo_sync_inventory_entries, public.repo_sync_inventory_seals,
    public.repo_sync_inventory_result FROM PUBLIC, bind_worker;
REVOKE ALL ON FUNCTION
    public.repo_sync_lock_inventory_phase(jsonb, bigint),
    public.repo_sync_inventory_path_kind(public.repo_relative_path),
    public.repo_sync_record_inventory_page(jsonb, bigint, jsonb),
    public.repo_sync_seal_inventory(jsonb, bigint, integer, text),
    public.repo_sync_read_inventory(bigint),
    public.repo_sync_read_inventory_entries(bigint, text, integer, integer)
    FROM PUBLIC, bind_worker;

GRANT EXECUTE ON FUNCTION
    public.repo_sync_record_inventory_page(jsonb, bigint, jsonb),
    public.repo_sync_seal_inventory(jsonb, bigint, integer, text),
    public.repo_sync_read_inventory(bigint),
    public.repo_sync_read_inventory_entries(bigint, text, integer, integer)
    TO bind_worker;
