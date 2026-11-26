CREATE FUNCTION public.loader_install_positions(p_shard integer, p_first bigint)
RETURNS TABLE(project_id bigint, segment_id bigint, record_index integer)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    candidate bigint;
    pending bigint[] := '{}';
    previous_project text := coalesce(current_setting('bind.project_id', true), '');
BEGIN
    -- Most units belong to projects that already have a sample. Check through
    -- the tenant policy before walking the prepared log membership.
    FOR candidate IN
        SELECT DISTINCT ledger.project_id
        FROM public.loader_units AS unit
        JOIN public.loader_unit_segments AS segment USING (shard_id, first_ordinal)
        JOIN public.usage_ledger AS ledger ON ledger.segment_id = segment.ordinal
        JOIN public.loader_raw_project_states AS state ON state.project_id = ledger.project_id
        JOIN public.loader_raw_snapshots AS snapshot ON snapshot.version = unit.snapshot_version
        WHERE (unit.shard_id, unit.first_ordinal) = (p_shard, p_first)
            AND unit.settled_at IS NOT NULL AND unit.first_finished_at IS NOT NULL AND NOT state.deleted
            AND snapshot.projects->(ledger.project_id::text)->'registry_empty' = 'true'::jsonb
    LOOP
        PERFORM set_config('bind.project_id', candidate::text, true);
        IF NOT EXISTS (SELECT FROM public.project_install_progress AS progress WHERE progress.project_id = candidate) THEN
            pending := array_append(pending, candidate);
        END IF;
    END LOOP;
    PERFORM set_config('bind.project_id', previous_project, true);
    IF cardinality(pending) = 0 THEN
        RETURN;
    END IF;

    RETURN QUERY
        SELECT DISTINCT ON (ledger.project_id) ledger.project_id, ledger.segment_id,
            mod(position.seq::numeric, 16777216)::integer
        FROM public.loader_unit_parts AS part
        CROSS JOIN LATERAL ROWS FROM (jsonb_array_elements_text(part.rec_seqs),
            jsonb_array_elements(part.payloads)) AS position(seq, payload)
        JOIN public.usage_ledger AS ledger ON ledger.project_id = (position.payload->>1)::bigint
            AND ledger.segment_id = div(position.seq::numeric, 16777216)::bigint
        WHERE (part.shard_id, part.first_ordinal) = (p_shard, p_first) AND part.table_name = 'logs'
            AND ledger.project_id = ANY(pending)
        ORDER BY ledger.project_id, position.seq::numeric;
END;
$$;

CREATE FUNCTION public.loader_observe_raw_install_record(p_project bigint, p_segment bigint, p_index integer,
    p_observed_ns bigint, p_service text, p_env text, p_release text, p_severity smallint, p_body text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    received text;
    sample_body jsonb;
    safe_body text;
    failed_constraint text;
BEGIN
    PERFORM 1 FROM public.loader_unit_segments AS segment
    JOIN public.loader_units AS unit USING (shard_id, first_ordinal)
    JOIN public.loader_raw_snapshots AS snapshot ON snapshot.version = unit.snapshot_version
    JOIN public.loader_raw_project_states AS state ON state.project_id = p_project
    WHERE segment.ordinal = p_segment AND NOT state.deleted
        AND snapshot.projects->(p_project::text)->'registry_empty' = 'true'::jsonb
    FOR SHARE OF state;
    IF NOT FOUND THEN
        RETURN false;
    END IF;

    -- Bound the JSON encoding as well as the normalized output, and preserve
    -- the first sample when its body cannot be represented as bounded jsonb.
    IF octet_length(p_body) <= 4096 AND pg_input_is_valid(p_body, 'jsonb') THEN
        safe_body := public.install_sample_redact((p_body::jsonb)::text);
        IF octet_length(safe_body) <= 4096 THEN
            sample_body := safe_body::jsonb;
        END IF;
    END IF;
    p_service := public.install_sample_redact(p_service);
    p_env := public.install_sample_redact(p_env);
    p_release := public.install_sample_redact(nullif(p_release, ''));
    received := to_char(to_timestamp(p_observed_ns / 1000000000) AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS')
        || '.' || lpad((p_observed_ns % 1000000000)::text, 9, '0') || 'Z';

    -- The pinned raw path has an empty registry. Client call sites and OAuth
    -- identities do not establish a repo match or a project repo connection.
    RETURN public.loader_observe_install_record(p_project, p_segment, p_index, received,
        CASE WHEN octet_length(to_json(p_service)::text) > 256 THEN '<omitted>' ELSE p_service END,
        CASE WHEN octet_length(to_json(p_env)::text) > 256 THEN '<omitted>' ELSE p_env END,
        CASE WHEN octet_length(to_json(p_release)::text) > 256 THEN '<omitted>' ELSE p_release END,
        p_severity, coalesce(sample_body, '"<omitted>"'::jsonb), 'unmatched', NULL, NULL);
EXCEPTION WHEN foreign_key_violation THEN
    -- A project can be physically removed between the segment write and finish.
    GET STACKED DIAGNOSTICS failed_constraint = CONSTRAINT_NAME;
    IF failed_constraint = 'project_install_progress_project_id_fkey' THEN
        RETURN false;
    END IF;
    RAISE;
END;
$$;

CREATE FUNCTION public.loader_purge_deleted_install_sample() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    previous_project text := coalesce(current_setting('bind.project_id', true), '');
BEGIN
    PERFORM set_config('bind.project_id', NEW.project_id::text, true);
    DELETE FROM public.project_install_progress WHERE project_id = NEW.project_id;
    PERFORM set_config('bind.project_id', previous_project, true);
    RETURN NULL;
END;
$$;

CREATE TRIGGER loader_purge_deleted_install_sample
AFTER INSERT OR UPDATE OF deleted ON public.loader_raw_project_states
FOR EACH ROW WHEN (NEW.deleted) EXECUTE FUNCTION public.loader_purge_deleted_install_sample();

REVOKE EXECUTE ON FUNCTION public.loader_install_positions(integer, bigint),
    public.loader_observe_raw_install_record(bigint, bigint, integer, bigint, text, text, text, smallint, text),
    public.loader_purge_deleted_install_sample() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.loader_install_positions(integer, bigint),
    public.loader_observe_raw_install_record(bigint, bigint, integer, bigint, text, text, text, smallint, text)
    TO bind_loader;
