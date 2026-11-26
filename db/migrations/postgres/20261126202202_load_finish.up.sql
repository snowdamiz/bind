ALTER TABLE public.loader_units
    ADD COLUMN first_finished_at timestamptz,
    ADD COLUMN log_rows integer,
    ADD COLUMN event_rows integer,
    ADD CHECK (
        (first_finished_at IS NULL AND log_rows IS NULL AND event_rows IS NULL)
        OR (first_finished_at IS NOT NULL AND log_rows IS NOT NULL AND event_rows IS NOT NULL
            AND log_rows BETWEEN 0 AND original_rows AND event_rows BETWEEN 0 AND log_rows)
    );

CREATE TABLE public.loader_segment_trailers (
    segment_id bigint PRIMARY KEY REFERENCES public.loader_unit_segments (ordinal),
    wire_billable_bytes bigint NOT NULL CHECK (wire_billable_bytes >= 0),
    project_counts jsonb NOT NULL CHECK (jsonb_typeof(project_counts) = 'array')
);

CREATE TABLE public.usage_ledger (
    segment_id bigint REFERENCES public.loader_segment_trailers (segment_id),
    -- Keep the charge when the source project or its records are deleted.
    project_id bigint CHECK (project_id BETWEEN 1 AND 4294967295),
    flush_ns bigint NOT NULL CHECK (flush_ns >= 0),
    record_count integer NOT NULL CHECK (record_count BETWEEN 1 AND 100000),
    billable_bytes bigint NOT NULL CHECK (billable_bytes >= record_count::bigint * 200),
    PRIMARY KEY (segment_id, project_id)
);

-- Keep the metadata transition for standalone claims. Pinned segments can
-- publish their loaded prefix only through the finish transaction.
ALTER FUNCTION public.loader_mark_segment_loaded(integer, bigint, bigint, bigint, boolean)
    RENAME TO loader_mark_segment_loaded_internal;

CREATE FUNCTION public.loader_mark_segment_loaded(p_shard integer, p_epoch bigint, p_ordinal bigint,
    p_flush_ns bigint, p_closed boolean) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
BEGIN
    PERFORM public.loader_lock_lease(p_shard, p_epoch);
    IF EXISTS (SELECT FROM public.loader_unit_segments WHERE ordinal = p_ordinal) THEN
        RAISE EXCEPTION 'pinned segments must be completed by loader_finish_unit' USING ERRCODE = '55000';
    END IF;
    PERFORM public.loader_mark_segment_loaded_internal(p_shard, p_epoch, p_ordinal, p_flush_ns, p_closed);
END;
$$;

-- Each source position has [billable_bytes, deleted], or null for a bad row.
-- The manifest supplies identity and project. Only a planned log can bill.
CREATE FUNCTION public.loader_record_first_finish(p_shard integer, p_first bigint,
    p_batches jsonb, p_segments jsonb, p_log_rows integer) RETURNS void
    LANGUAGE plpgsql SET search_path = pg_catalog
AS $$
DECLARE
    member public.loader_unit_segments;
    input record;
    known_bytes bigint;
    bad_rows integer;
    matched_rows integer;
BEGIN
    IF jsonb_typeof(p_segments) IS DISTINCT FROM 'object'
        OR (SELECT count(*) FROM jsonb_object_keys(p_segments)) <> (
            SELECT count(*) FROM public.loader_unit_segments WHERE (shard_id, first_ordinal) = (p_shard, p_first)
        ) THEN
        RAISE EXCEPTION 'finish evidence must cover the pinned segments' USING ERRCODE = '22023';
    END IF;

    FOR member IN
        SELECT * FROM public.loader_unit_segments WHERE (shard_id, first_ordinal) = (p_shard, p_first)
    LOOP
        IF jsonb_typeof(p_segments->member.ordinal::text) IS DISTINCT FROM 'object' THEN
            RAISE EXCEPTION 'finish evidence is missing segment %', member.ordinal USING ERRCODE = '22023';
        END IF;
        SELECT * INTO input FROM jsonb_to_record(p_segments->member.ordinal::text) AS evidence(
            wire_sha256 text, wire_billable_bytes bigint, counts jsonb, records jsonb);
        IF input.wire_sha256 IS DISTINCT FROM member.wire_sha256
            OR input.wire_billable_bytes IS NULL
            OR input.wire_billable_bytes NOT BETWEEN 0 AND 16777216 + member.original_rows * 200
            OR jsonb_typeof(input.counts) IS DISTINCT FROM 'array'
            OR jsonb_typeof(input.records) IS DISTINCT FROM 'array'
            OR jsonb_array_length(input.records) <> member.original_rows THEN
            RAISE EXCEPTION 'finish evidence differs from pinned segment %', member.ordinal USING ERRCODE = '22023';
        END IF;

        IF EXISTS (
            SELECT FROM jsonb_array_elements(input.records) AS source(row)
            WHERE row <> 'null'::jsonb AND (
                jsonb_typeof(row) IS DISTINCT FROM 'array'
                OR jsonb_typeof(row->0) IS DISTINCT FROM 'number'
                OR (row->>0) COLLATE "C" !~ '^[1-9][0-9]{2,7}$'
                OR (row->>0)::numeric NOT BETWEEN 200 AND 16777216
                OR jsonb_typeof(row->1) IS DISTINCT FROM 'boolean'
                OR row->2 IS NOT NULL
            )
        ) THEN
            RAISE EXCEPTION 'invalid record evidence for segment %', member.ordinal USING ERRCODE = '22023';
        END IF;
        SELECT coalesce(sum((row->>0)::integer), 0), count(*) FILTER (WHERE row = 'null'::jsonb)
        INTO known_bytes, bad_rows FROM jsonb_array_elements(input.records) AS source(row);
        IF known_bytes + bad_rows * 200 > input.wire_billable_bytes
            OR (bad_rows = 0 AND known_bytes <> input.wire_billable_bytes) THEN
            RAISE EXCEPTION 'byte evidence differs from trailer for segment %', member.ordinal
                USING ERRCODE = '22023';
        END IF;

        IF EXISTS (
            WITH counts AS (
                SELECT * FROM jsonb_to_recordset(input.counts) AS entry(
                    project_id bigint, accepted bigint, unknown_key bigint, rate_limit bigint,
                    quota bigint, oversize bigint)
            ), expected AS (
                SELECT (value->>2)::bigint AS project_id, count(*) AS accepted
                FROM jsonb_array_elements(p_batches)
                WHERE (value->>0)::bigint = member.ordinal
                GROUP BY 1
            )
            SELECT FROM counts FULL JOIN expected USING (project_id)
            WHERE (counts.project_id IS NOT NULL AND counts.project_id NOT BETWEEN 1 AND 4294967295)
                OR counts.accepted IS DISTINCT FROM coalesce(expected.accepted, 0)
                OR least(counts.unknown_key, counts.rate_limit, counts.quota, counts.oversize) < 0
                OR counts.unknown_key IS NULL OR counts.rate_limit IS NULL
                OR counts.quota IS NULL OR counts.oversize IS NULL
            UNION ALL
            SELECT FROM counts GROUP BY project_id HAVING count(*) > 1
        ) THEN
            RAISE EXCEPTION 'invalid trailer counts for segment %', member.ordinal USING ERRCODE = '22023';
        END IF;

        INSERT INTO public.loader_segment_trailers (segment_id, wire_billable_bytes, project_counts)
        VALUES (member.ordinal, input.wire_billable_bytes, input.counts);
    END LOOP;

    WITH planned AS (
        SELECT div(id::numeric, 16777216)::bigint AS segment_id, mod(id::numeric, 16777216)::integer AS index,
            (payload->>1)::bigint AS project_id
        FROM public.loader_unit_parts AS part
        CROSS JOIN LATERAL ROWS FROM (jsonb_array_elements_text(part.rec_seqs),
            jsonb_array_elements(part.payloads)) AS row(id, payload)
        WHERE (part.shard_id, part.first_ordinal) = (p_shard, p_first) AND part.table_name = 'logs'
    ), source AS (
        SELECT segment_id::bigint, position - 1 AS index, row
        FROM jsonb_each(p_segments) AS segment(segment_id, evidence)
        CROSS JOIN LATERAL jsonb_array_elements(evidence->'records') WITH ORDINALITY AS source(row, position)
    ), matched AS MATERIALIZED (
        SELECT segment_id, project_id, (source.row->>0)::integer AS bytes,
            (source.row->>1)::boolean AS deleted
        FROM planned JOIN source USING (segment_id, index)
        WHERE jsonb_typeof(source.row) = 'array'
    ), charges AS (
        INSERT INTO public.usage_ledger (segment_id, project_id, flush_ns, record_count, billable_bytes)
        SELECT segment_id, project_id, trailer.flush_ns, count(*), sum(bytes)
        FROM matched JOIN public.loader_unit_segments AS trailer ON trailer.ordinal = matched.segment_id
        WHERE NOT deleted
        GROUP BY segment_id, project_id, trailer.flush_ns
    )
    SELECT count(*) INTO matched_rows FROM matched;
    IF matched_rows <> p_log_rows THEN
        RAISE EXCEPTION 'finish evidence is missing planned log positions' USING ERRCODE = '22023';
    END IF;
END;
$$;

CREATE FUNCTION public.loader_finish_unit(p_shard integer, p_epoch bigint, p_first bigint,
    p_target text, p_segments jsonb) RETURNS TABLE (log_rows integer, event_rows integer)
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    unit public.loader_units;
    member public.loader_unit_segments;
    logs integer;
    events integer;
    drops integer;
BEGIN
    PERFORM public.loader_lock_lease(p_shard, p_epoch);
    SELECT * INTO STRICT unit FROM public.loader_units WHERE (shard_id, first_ordinal) = (p_shard, p_first);
    IF unit.target_incarnation IS DISTINCT FROM p_target THEN
        RAISE EXCEPTION 'load unit target changed before finish' USING ERRCODE = '55000';
    END IF;

    IF unit.settled_at IS NOT NULL THEN
        IF unit.first_finished_at IS NULL THEN
            RAISE EXCEPTION 'settled unit predates billing metadata' USING ERRCODE = '55000';
        END IF;
        RETURN QUERY SELECT unit.log_rows, unit.event_rows;
        RETURN;
    END IF;

    PERFORM public.loader_check_unit_finish(p_shard, p_epoch, p_first, p_target);
    SELECT coalesce(sum(jsonb_array_length(rec_seqs)) FILTER (WHERE table_name = 'logs'), 0),
        coalesce(sum(jsonb_array_length(rec_seqs)) FILTER (WHERE table_name = 'events'), 0)
    INTO logs, events FROM public.loader_unit_parts WHERE (shard_id, first_ordinal) = (p_shard, p_first);
    SELECT sum(value::integer) INTO drops FROM jsonb_array_elements_text(unit.drop_counts);
    IF logs + drops <> unit.original_rows OR events > logs THEN
        RAISE EXCEPTION 'finished parts do not account for the pinned unit' USING ERRCODE = '55000';
    END IF;

    IF unit.first_finished_at IS NULL THEN
        PERFORM public.loader_record_first_finish(p_shard, p_first, unit.batch_request, p_segments, logs);
    END IF;

    FOR member IN
        SELECT * FROM public.loader_unit_segments
        WHERE (shard_id, first_ordinal) = (p_shard, p_first) ORDER BY ordinal
    LOOP
        PERFORM public.loader_mark_segment_loaded_internal(p_shard, p_epoch, member.ordinal,
            member.flush_ns, member.closed);
    END LOOP;

    UPDATE public.loader_units AS finished SET log_rows = logs, event_rows = events,
        first_finished_at = coalesce(finished.first_finished_at, clock_timestamp())
    WHERE (finished.shard_id, finished.first_ordinal) = (p_shard, p_first);
    PERFORM public.loader_settle_unit(p_shard, p_epoch, p_first, p_target);
    RETURN QUERY SELECT logs, events;
END;
$$;

REVOKE ALL ON public.loader_segment_trailers, public.usage_ledger FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION
    public.loader_mark_segment_loaded(integer, bigint, bigint, bigint, boolean),
    public.loader_record_first_finish(integer, bigint, jsonb, jsonb, integer),
    public.loader_finish_unit(integer, bigint, bigint, text, jsonb)
FROM PUBLIC;

DO $$
BEGIN
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'bind_loader') THEN
        REVOKE EXECUTE ON FUNCTION
            public.loader_mark_segment_loaded_internal(integer, bigint, bigint, bigint, boolean),
            public.loader_settle_unit(integer, bigint, bigint, text) FROM bind_loader;
        GRANT EXECUTE ON FUNCTION
            public.loader_mark_segment_loaded(integer, bigint, bigint, bigint, boolean),
            public.loader_finish_unit(integer, bigint, bigint, text, jsonb) TO bind_loader;
    END IF;
END;
$$;
