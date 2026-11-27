CREATE TABLE public.deploys (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    project_id bigint NOT NULL REFERENCES public.projects (id) ON DELETE CASCADE,
    occurred_at timestamptz NOT NULL CHECK (isfinite(occurred_at)),
    service text COLLATE "C" NOT NULL CHECK (octet_length(service) <= 1024 AND service ~ '[^[:space:]]'),
    release text COLLATE "C" NOT NULL CHECK (octet_length(release) <= 1024 AND release ~ '[^[:space:]]'),
    commit_sha text COLLATE "C" CHECK (commit_sha ~ '^[0-9a-f]{40}$'),
    commit_url text COLLATE "C" CHECK (commit_url IS NULL OR (
        commit_sha IS NOT NULL
        AND commit_url ~ '^https://github[.]com/[A-Za-z0-9-]{1,39}/(?![.]{1,2}/)[A-Za-z0-9_.-]{1,100}/commit/[0-9a-f]{40}$'
        AND right(commit_url, 40) = commit_sha
    )),
    origin text NOT NULL CHECK (origin IN ('first_release_record', 'deployment_status', 'push')),
    CHECK (origin <> 'first_release_record' OR (commit_sha IS NULL AND commit_url IS NULL))
);

CREATE INDEX deploys_project_time_idx ON public.deploys (project_id, occurred_at, id);
CREATE UNIQUE INDEX deploys_first_release_record_idx ON public.deploys (project_id, service, release)
    WHERE origin = 'first_release_record';

ALTER TABLE public.deploys ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.deploys FORCE ROW LEVEL SECURITY;
CREATE POLICY deploys_scope ON public.deploys
    USING (project_id = nullif(current_setting('bind.project_id', true), '')::bigint);
REVOKE ALL ON public.deploys FROM PUBLIC;
GRANT SELECT ON public.deploys TO bind_api;

ALTER FUNCTION public.loader_record_first_finish(integer, bigint, jsonb, jsonb, integer)
    RENAME TO loader_record_first_finish_billing;

-- The fenced first finish validates the segment receipts and position count
-- before this reads the optional metadata from the same hash-bound sources.
CREATE FUNCTION public.loader_record_first_finish(p_shard integer, p_first bigint,
    p_batches jsonb, p_segments jsonb, p_log_rows integer) RETURNS void
    LANGUAGE plpgsql SET search_path = pg_catalog
AS $$
DECLARE
    candidate record;
    failed_constraint text;
    previous_project text := coalesce(current_setting('bind.project_id', true), '');
BEGIN
    PERFORM public.loader_record_first_finish_billing(p_shard, p_first, p_batches, p_segments, p_log_rows);
    IF p_log_rows = 0 THEN
        RETURN;
    END IF;

    FOR candidate IN
        WITH source AS (
            SELECT segment_id::bigint, position - 1 AS record_index, observation
            FROM jsonb_each(p_segments) AS segment(segment_id, evidence)
            CROSS JOIN LATERAL ROWS FROM (
                jsonb_array_elements(evidence->'records'),
                jsonb_array_elements(CASE
                    WHEN jsonb_typeof(evidence->'release_observations') = 'array' THEN
                        CASE WHEN jsonb_array_length(evidence->'release_observations') = jsonb_array_length(evidence->'records')
                            THEN evidence->'release_observations' ELSE '[]'::jsonb END
                    ELSE '[]'::jsonb
                END)
            ) WITH ORDINALITY AS source(billing, observation, position)
            WHERE billing->1 = 'false'::jsonb AND jsonb_typeof(observation->0) = 'string'
                AND jsonb_typeof(observation->1) = 'string' AND jsonb_typeof(observation->2) = 'number'
                AND observation->3 IS NULL
        ), planned AS (
            SELECT div(seq::numeric, 16777216)::bigint AS segment_id,
                mod(seq::numeric, 16777216)::integer AS record_index, (payload->>1)::bigint AS project_id
            FROM public.loader_unit_parts AS part
            CROSS JOIN LATERAL ROWS FROM (jsonb_array_elements_text(part.rec_seqs),
                jsonb_array_elements(part.payloads)) AS row(seq, payload)
            WHERE (part.shard_id, part.first_ordinal, part.table_name) = (p_shard, p_first, 'logs')
        ), matched AS (
            SELECT project_id, (observation->>0) COLLATE "C" AS service, (observation->>1) COLLATE "C" AS release,
                CASE WHEN pg_input_is_valid(observation->>2, 'bigint') THEN (observation->>2)::bigint END AS observed_ns
            FROM source JOIN planned USING (segment_id, record_index)
        ), first_seen AS MATERIALIZED (
            SELECT project_id, service, release, min(observed_ns) / 1000 AS observed_us
            FROM matched
            WHERE observed_ns >= 0 AND octet_length(service) <= 1024 AND octet_length(release) <= 1024
                AND service ~ '[^[:space:]]' AND release ~ '[^[:space:]]'
            GROUP BY project_id, service, release
        ), live AS MATERIALIZED (
            SELECT state.project_id FROM public.loader_lock_raw_project_states(
                ARRAY(SELECT DISTINCT project_id FROM first_seen)) AS state WHERE NOT state.deleted
        )
        SELECT project_id, jsonb_agg(jsonb_build_array(service, release, observed_us)) AS releases
        FROM first_seen JOIN live USING (project_id)
        GROUP BY project_id ORDER BY project_id
    LOOP
        PERFORM set_config('bind.project_id', candidate.project_id::text, true);
        BEGIN
            INSERT INTO public.deploys (project_id, occurred_at, service, release, origin)
            SELECT candidate.project_id, to_timestamp((observed_us / 1000000)::double precision)
                + (observed_us % 1000000) * interval '1 microsecond', release->>0, release->>1, 'first_release_record'
            FROM jsonb_array_elements(candidate.releases) AS entry(release)
            CROSS JOIN LATERAL (SELECT (release->>2)::bigint AS observed_us) AS stamp
            ORDER BY (release->>0) COLLATE "C", (release->>1) COLLATE "C"
            ON CONFLICT (project_id, service, release) WHERE origin = 'first_release_record' DO NOTHING;
        EXCEPTION WHEN foreign_key_violation THEN
            GET STACKED DIAGNOSTICS failed_constraint = CONSTRAINT_NAME;
            IF failed_constraint <> 'deploys_project_id_fkey' THEN
                RAISE;
            END IF;
        END;
    END LOOP;
    PERFORM set_config('bind.project_id', previous_project, true);
END;
$$;

CREATE FUNCTION public.loader_purge_deleted_deploys() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    previous_project text := coalesce(current_setting('bind.project_id', true), '');
BEGIN
    PERFORM set_config('bind.project_id', NEW.project_id::text, true);
    DELETE FROM public.deploys WHERE project_id = NEW.project_id;
    PERFORM set_config('bind.project_id', previous_project, true);
    RETURN NULL;
END;
$$;

CREATE TRIGGER loader_purge_deleted_deploys
AFTER INSERT OR UPDATE OF deleted ON public.loader_raw_project_states
FOR EACH ROW WHEN (NEW.deleted) EXECUTE FUNCTION public.loader_purge_deleted_deploys();

REVOKE EXECUTE ON FUNCTION public.loader_record_first_finish(integer, bigint, jsonb, jsonb, integer),
    public.loader_purge_deleted_deploys() FROM PUBLIC;
