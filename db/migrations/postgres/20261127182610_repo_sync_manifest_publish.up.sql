CREATE FUNCTION public.repo_sync_publish_manifest(
    p_context jsonb, p_revision bigint, p_provider_head public.repo_git_sha,
    p_inventory text, p_resolution text, p_outcomes jsonb
) RETURNS SETOF public.repo_sync_run_result
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    run public.repo_sync_runs%ROWTYPE;
    source_count bigint;
    joined_count bigint;
    matches boolean;
    file_ids bigint[];
BEGIN
    IF NOT public.repo_sync_lock_revision(p_revision, true) THEN
        RAISE EXCEPTION 'repo.sync publish revision is no longer current' USING ERRCODE = '55000';
    END IF;
    SELECT * INTO STRICT run FROM public.repo_sync_runs WHERE revision = p_revision;
    IF run.state NOT IN ('active', 'accepted') OR run.head_sha IS DISTINCT FROM p_provider_head THEN
        RAISE EXCEPTION 'repo.sync publish head or revision changed' USING ERRCODE = '55000';
    END IF;
    IF p_context->'args' IS DISTINCT FROM jsonb_build_object('phase', 'publish', 'revision', p_revision)
       OR NOT EXISTS (
           SELECT FROM mesh_jobs.receipts AS receipt
           WHERE receipt.namespace = 'bind-github'
               AND receipt.request_key = 'repo.sync.publish.v1/' || p_revision::text
               AND receipt.receipt->>'id' = p_context->>'id'
               AND receipt.receipt->>'effect_key' = p_context->>'effect_key'
               AND receipt.receipt->'inserted' = 'true'::jsonb
               AND receipt.receipt->'conflict' = 'false'::jsonb
       ) OR NOT public.lock_repo_sync_index_attempt(p_context) THEN
        RAISE EXCEPTION 'repo.sync publication requires the live publish Jobs claim' USING ERRCODE = '42501';
    END IF;
    IF NOT EXISTS (SELECT FROM public.repo_sync_inventory_seals AS seal
        WHERE seal.revision = p_revision AND seal.inventory_digest = p_inventory COLLATE "C")
    THEN
        RAISE EXCEPTION 'repo.sync publication requires the sealed inventory' USING ERRCODE = '23514';
    END IF;
    IF p_resolution IS NULL OR p_resolution COLLATE "C" !~ '^[0-9a-f]{64}$'
       OR jsonb_typeof(p_outcomes) IS DISTINCT FROM 'array' THEN
        RAISE EXCEPTION 'invalid repo.sync resolution coverage' USING ERRCODE = '22023';
    END IF;
    SELECT count(*) INTO source_count FROM public.repo_sync_inventory_entries
        WHERE revision = p_revision AND kind = 'source';
    IF jsonb_array_length(p_outcomes) <> source_count OR octet_length(p_outcomes::text) > 8388608 THEN
        RAISE EXCEPTION 'repo.sync resolution coverage has the wrong size' USING ERRCODE = '23514';
    END IF;
    IF EXISTS (
        SELECT FROM jsonb_array_elements(p_outcomes) AS proof(item)
        WHERE item IS DISTINCT FROM jsonb_build_object('ordinal', item->'ordinal', 'outcome', item->'outcome')
            OR jsonb_typeof(item->'ordinal') IS DISTINCT FROM 'number'
            OR (item->>'ordinal') COLLATE "C" !~ '^[1-9][0-9]{0,4}$'
            OR jsonb_typeof(item->'outcome') IS DISTINCT FROM 'string'
            OR ((item->>'outcome') NOT IN ('poison', 'excluded')
                AND (item->>'outcome') COLLATE "C" !~ '^([0-9a-f]{2})+$')
    ) THEN
        RAISE EXCEPTION 'invalid repo.sync file disposition' USING ERRCODE = '22023';
    END IF;

    WITH expected AS (
        SELECT e.ordinal, e.path, e.blob_sha,
            CASE substring(e.path FROM '[.]([^.]*)$')
                WHEN 'mts' THEN 'ts' WHEN 'cts' THEN 'ts'
                WHEN 'mjs' THEN 'js' WHEN 'cjs' THEN 'js'
                ELSE substring(e.path FROM '[.]([^.]*)$')
            END AS language
        FROM public.repo_sync_inventory_entries AS e
        WHERE e.revision = p_revision AND e.kind = 'source'
    ), supplied AS (
        SELECT proof.ordinal, proof.outcome,
            CASE WHEN proof.outcome NOT IN ('poison', 'excluded') THEN decode(proof.outcome, 'hex') END AS resolve_hash
        FROM jsonb_to_recordset(p_outcomes) AS proof(ordinal integer, outcome text)
    )
    SELECT count(*), coalesce(bool_and(f.id IS NOT NULL OR b.status IS NOT NULL), true),
        coalesce(array_agg(f.id ORDER BY e.ordinal) FILTER (WHERE f.id IS NOT NULL), '{}'::bigint[])
        INTO joined_count, matches, file_ids
    FROM expected e
    LEFT JOIN supplied p ON p.ordinal = e.ordinal
    LEFT JOIN public.repo_file_indexes f
        ON (f.project_id, f.repo_id, f.path, f.blob_sha, f.resolve_hash, f.extractor_version, f.language) =
            (run.project_id, run.repo_id, e.path, e.blob_sha, p.resolve_hash, run.extractor_version, e.language)
    LEFT JOIN public.index_blob_facts b
        ON p.outcome IN ('poison', 'excluded')
        AND (b.project_id, b.repo_id, b.blob_sha, b.extractor_version, b.language, b.status) =
            (run.project_id, run.repo_id, e.blob_sha, run.extractor_version, e.language, p.outcome);
    IF joined_count <> source_count OR NOT matches THEN
        RAISE EXCEPTION 'repo.sync file dispositions do not prove complete coverage' USING ERRCODE = '23514';
    END IF;

    INSERT INTO public.repo_snapshots (project_id, repo_id, commit_sha, extractor_version, file_index_ids)
        VALUES (run.project_id, run.repo_id, run.head_sha, run.extractor_version, file_ids)
        ON CONFLICT (project_id, repo_id, commit_sha, extractor_version) DO NOTHING;
    RETURN QUERY SELECT * FROM public.repo_sync_accept_manifest(
        p_revision, p_provider_head, p_inventory, p_resolution, file_ids);
    IF NOT public.lock_repo_sync_index_attempt(p_context) THEN
        RAISE EXCEPTION 'repo.sync publish lease expired before commit' USING ERRCODE = '42501';
    END IF;
END;
$$;

-- A direct snapshot writer must use the guarded publisher for a commit that
-- already has a durable sync run. Older snapshots remain readable.
CREATE FUNCTION public.repo_sync_require_published_snapshot() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF EXISTS (SELECT FROM public.repo_sync_runs AS run
        WHERE (run.project_id, run.repo_id, run.head_sha, run.extractor_version) =
            (NEW.project_id, NEW.repo_id, NEW.commit_sha, NEW.extractor_version))
       AND NOT EXISTS (
           SELECT FROM public.repo_sync_runs AS run
           JOIN public.repo_sync_inventory_seals seal USING (revision)
           WHERE (run.project_id, run.repo_id, run.accepted_sha, run.extractor_version, run.inventory_digest) =
               (NEW.project_id, NEW.repo_id, NEW.commit_sha, NEW.extractor_version, seal.inventory_digest)
               AND run.state = 'accepted'
       ) THEN
        RAISE EXCEPTION 'repo.sync snapshot requires a verified publication receipt' USING ERRCODE = '23514';
    END IF;
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER repo_sync_published_snapshot AFTER INSERT ON public.repo_snapshots
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION public.repo_sync_require_published_snapshot();

REVOKE ALL ON FUNCTION public.repo_sync_publish_manifest(jsonb, bigint, public.repo_git_sha, text, text, jsonb),
    public.repo_sync_require_published_snapshot() FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.repo_sync_accept_manifest(bigint, public.repo_git_sha, text, text, bigint[])
    FROM bind_worker;
GRANT EXECUTE ON FUNCTION public.repo_sync_publish_manifest(jsonb, bigint, public.repo_git_sha, text, text, jsonb)
    TO bind_worker;
