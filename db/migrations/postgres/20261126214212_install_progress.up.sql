CREATE TABLE public.project_install_progress (
    project_id bigint PRIMARY KEY REFERENCES public.projects (id) ON DELETE CASCADE,
    segment_id bigint NOT NULL REFERENCES public.loader_unit_segments (ordinal),
    record_index integer NOT NULL CHECK (record_index >= 0),
    received_at timestamptz NOT NULL CHECK (received_at >= timestamptz '0001-01-01 UTC'
        AND received_at < timestamptz '10000-01-01 UTC'),
    service text NOT NULL,
    env text NOT NULL,
    release text,
    severity smallint NOT NULL CHECK (severity BETWEEN 0 AND 24),
    body jsonb NOT NULL,
    shape text NOT NULL CHECK (shape IN ('matched', 'unmatched', 'no_repo')),
    file text,
    line integer,
    CHECK (
        (shape = 'matched' AND file IS NOT NULL AND line IS NOT NULL AND line > 0)
        OR (shape <> 'matched' AND file IS NULL AND line IS NULL)
    )
);

ALTER TABLE public.project_install_progress ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.project_install_progress FORCE ROW LEVEL SECURITY;
CREATE POLICY project_install_progress_scope ON public.project_install_progress
    USING (project_id = nullif(current_setting('bind.project_id', true), '')::bigint);

CREATE FUNCTION public.install_sample_redact(value text) RETURNS text
    LANGUAGE sql IMMUTABLE STRICT SET search_path = pg_catalog
AS $$
    SELECT regexp_replace(value COLLATE "C",
        '(bpk|bsk|bpat|bprj)_[0-9A-Za-z]{8}_[0-9A-Za-z]+|__Host-bind_session=[0-9a-f]{64}',
        '<redacted>', 'g')
$$;

-- Run after finish with the eligible, redacted sample selected by the loader.
-- The first observation to commit wins, including under retries and replay.
CREATE FUNCTION public.loader_observe_install_record(
    p_project bigint, p_segment bigint, p_index integer, p_received_at text,
    p_service text, p_env text, p_release text, p_severity smallint, p_body jsonb,
    p_shape text, p_file text, p_line integer
) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    affected integer;
    previous_project text := coalesce(current_setting('bind.project_id', true), '');
    stamp text[];
    received_at_utc timestamptz;
BEGIN
    stamp := regexp_match(p_received_at COLLATE "C",
        '^([0-9]{4}-[0-9]{2}-[0-9]{2}T(?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](?:[.][0-9]{1,9})?)'
        '(?:Z|([+-])([01][0-9]|2[0-3]):([0-5][0-9]))$');
    IF stamp IS NULL THEN
        RAISE EXCEPTION 'expected an RFC 3339 receive timestamp' USING ERRCODE = '22007';
    END IF;
    received_at_utc := stamp[1]::timestamp AT TIME ZONE 'UTC';
    IF stamp[2] IS NOT NULL THEN
        received_at_utc := received_at_utc - make_interval(
            mins => (stamp[3]::integer * 60 + stamp[4]::integer) * CASE stamp[2] WHEN '+' THEN 1 ELSE -1 END);
    END IF;

    IF NOT EXISTS (
        SELECT
        FROM public.loader_unit_segments AS segment
        JOIN public.loader_units AS unit USING (shard_id, first_ordinal)
        JOIN public.usage_ledger AS ledger ON ledger.segment_id = segment.ordinal
            AND ledger.project_id = p_project
        JOIN public.loader_unit_parts AS part USING (shard_id, first_ordinal)
        CROSS JOIN LATERAL jsonb_array_elements_text(part.rec_seqs)
            WITH ORDINALITY AS position(rec_seq, offset_in_part)
        WHERE segment.ordinal = p_segment
            AND p_index >= 0 AND p_index < segment.original_rows
            AND unit.settled_at IS NOT NULL AND unit.first_finished_at IS NOT NULL
            AND part.table_name = 'logs'
            AND position.rec_seq = (p_segment::numeric * 16777216 + p_index)::text
            AND (part.payloads->((position.offset_in_part - 1)::integer)->>1)::bigint = p_project
    ) THEN
        RAISE EXCEPTION 'install observation requires a finished log position in the project' USING ERRCODE = '55000';
    END IF;

    PERFORM set_config('bind.project_id', p_project::text, true);
    INSERT INTO public.project_install_progress (
        project_id, segment_id, record_index, received_at, service, env, release, severity, body, shape, file, line
    ) VALUES (
        p_project, p_segment, p_index, received_at_utc,
        public.install_sample_redact(p_service), public.install_sample_redact(p_env),
        public.install_sample_redact(p_release), p_severity,
        public.install_sample_redact(coalesce(p_body, 'null'::jsonb)::text)::jsonb,
        p_shape, public.install_sample_redact(p_file), p_line
    ) ON CONFLICT (project_id) DO NOTHING;
    GET DIAGNOSTICS affected = ROW_COUNT;
    PERFORM set_config('bind.project_id', previous_project, true);
    RETURN affected = 1;
END;
$$;

REVOKE ALL ON public.project_install_progress FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.install_sample_redact(text),
    public.loader_observe_install_record(bigint, bigint, integer, text, text, text, text, smallint, jsonb, text, text, integer)
    FROM PUBLIC;

DO $$
BEGIN
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'bind_api') THEN
        GRANT SELECT ON public.project_install_progress TO bind_api;
    END IF;
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'bind_loader') THEN
        GRANT EXECUTE ON FUNCTION
            public.loader_observe_install_record(bigint, bigint, integer, text, text, text, text, smallint, jsonb, text, text, integer)
            TO bind_loader;
    END IF;
END;
$$;
