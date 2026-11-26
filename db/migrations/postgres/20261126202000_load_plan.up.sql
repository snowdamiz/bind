CREATE TABLE public.loader_units (
    shard_id integer NOT NULL REFERENCES public.loader_shards (shard_id),
    first_ordinal bigint NOT NULL REFERENCES public.loader_segments (ordinal),
    snapshot_version bigint NOT NULL CHECK (snapshot_version >= 0),
    retention jsonb NOT NULL,
    segment_request jsonb NOT NULL,
    original_rows integer NOT NULL CHECK (original_rows BETWEEN 0 AND 100000),
    batch_request jsonb,
    batch_selection jsonb,
    manifest_hash bytea,
    drop_counts jsonb,
    target_incarnation text,
    settled_at timestamptz,
    PRIMARY KEY (shard_id, first_ordinal)
);

CREATE UNIQUE INDEX loader_units_active_shard_idx
    ON public.loader_units (shard_id) WHERE settled_at IS NULL;

CREATE TABLE public.loader_unit_segments (
    ordinal bigint PRIMARY KEY REFERENCES public.loader_segments (ordinal),
    shard_id integer NOT NULL,
    first_ordinal bigint NOT NULL,
    wire_sha256 text NOT NULL CHECK (wire_sha256 COLLATE "C" ~ '^[0-9a-f]{64}$'),
    original_rows integer NOT NULL CHECK (original_rows BETWEEN 0 AND 100000),
    flush_ns bigint NOT NULL CHECK (flush_ns >= 0),
    closed boolean NOT NULL,
    FOREIGN KEY (shard_id, first_ordinal) REFERENCES public.loader_units (shard_id, first_ordinal)
);

CREATE INDEX loader_unit_segments_unit_idx
    ON public.loader_unit_segments (shard_id, first_ordinal, ordinal);

CREATE TABLE public.batches_seen (
    project_id bigint REFERENCES public.projects (id) ON DELETE CASCADE,
    batch_id text CHECK (batch_id <> ''),
    ordinal bigint NOT NULL REFERENCES public.loader_unit_segments (ordinal),
    batch_position integer NOT NULL CHECK (batch_position >= 0),
    PRIMARY KEY (project_id, batch_id),
    UNIQUE (ordinal, batch_position)
);

CREATE TABLE public.loader_unit_parts (
    shard_id integer,
    first_ordinal bigint,
    chunk integer CHECK (chunk >= 0),
    table_name text CHECK (table_name IN ('logs', 'events')),
    partition_day integer CHECK (partition_day BETWEEN 0 AND 65535),
    rec_seqs jsonb NOT NULL,
    payloads jsonb NOT NULL,
    PRIMARY KEY (shard_id, first_ordinal, chunk, table_name, partition_day),
    FOREIGN KEY (shard_id, first_ordinal) REFERENCES public.loader_units (shard_id, first_ordinal)
);

CREATE TABLE public.loader_unit_marks (
    shard_id integer,
    first_ordinal bigint,
    chunk integer CHECK (chunk >= 0),
    table_name text CHECK (table_name IN ('logs', 'events')),
    PRIMARY KEY (shard_id, first_ordinal, chunk, table_name),
    FOREIGN KEY (shard_id, first_ordinal) REFERENCES public.loader_units (shard_id, first_ordinal)
);

CREATE FUNCTION public.loader_pin_unit(p_shard integer, p_epoch bigint, p_snapshot bigint,
    p_retention jsonb, p_segments jsonb) RETURNS bigint
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    active public.loader_units;
    input record;
    existing_claim public.loader_segments;
    assigned_ordinal bigint;
    ordinals bigint[] := '{}';
    expected bigint[];
    rows_total bigint := 0;
BEGIN
    PERFORM public.loader_lock_lease(p_shard, p_epoch);
    SELECT * INTO active FROM public.loader_units WHERE shard_id = p_shard AND settled_at IS NULL;
    IF FOUND THEN
        IF (active.snapshot_version, active.retention, active.segment_request)
                IS NOT DISTINCT FROM (p_snapshot, p_retention, p_segments) THEN
            RETURN active.first_ordinal;
        END IF;
        RAISE EXCEPTION 'resume the active load unit before making a new pin' USING ERRCODE = '55000';
    END IF;
    IF p_snapshot IS NULL OR p_snapshot < 0 OR jsonb_typeof(p_retention) IS DISTINCT FROM 'object'
        OR jsonb_typeof(p_segments) IS DISTINCT FROM 'array' OR p_segments = '[]'::jsonb THEN
        RAISE EXCEPTION 'pin requires a snapshot, retention map and segments' USING ERRCODE = '22023';
    END IF;
    IF EXISTS (SELECT FROM jsonb_each(p_retention) AS policy(project, days)
        WHERE project COLLATE "C" !~ '^[1-9][0-9]{0,9}$' OR project::numeric > 4294967295
            OR jsonb_typeof(days) <> 'number' OR days::text COLLATE "C" !~ '^[1-9][0-9]{0,4}$'
            OR days::numeric > 65535) THEN
        RAISE EXCEPTION 'invalid pinned project retention' USING ERRCODE = '22023';
    END IF;
    IF p_snapshot < (SELECT snapshot_version FROM public.loader_units WHERE shard_id = p_shard
        ORDER BY first_ordinal DESC LIMIT 1) THEN
        RAISE EXCEPTION 'snapshot pin regresses' USING ERRCODE = '55000';
    END IF;

    FOR input IN
        SELECT entry.* FROM jsonb_array_elements(p_segments) WITH ORDINALITY AS item(spec, position)
        CROSS JOIN LATERAL jsonb_to_record(item.spec) AS entry(
            gateway_id text, boot_id text, segment_no bigint, wire_sha256 text,
            original_rows integer, flush_ns bigint, closed boolean)
        ORDER BY item.position
    LOOP
        IF input.original_rows IS NULL OR input.original_rows < 0
            OR input.wire_sha256 IS NULL OR input.wire_sha256 COLLATE "C" !~ '^[0-9a-f]{64}$'
            OR input.flush_ns IS NULL OR input.flush_ns < 0 OR input.closed IS NULL THEN
            RAISE EXCEPTION 'invalid pinned segment metadata' USING ERRCODE = '22023';
        END IF;
        rows_total := rows_total + input.original_rows;
        IF rows_total > 100000 THEN
            RAISE EXCEPTION 'load unit exceeds 100000 original record positions' USING ERRCODE = '22023';
        END IF;
        assigned_ordinal := public.loader_claim_segment(p_shard, p_epoch, input.gateway_id,
            input.boot_id, input.segment_no);
        SELECT * INTO STRICT existing_claim FROM public.loader_segments WHERE ordinal = assigned_ordinal;
        IF existing_claim.flush_ns IS NOT NULL
            OR coalesce(ordinals[cardinality(ordinals)] >= assigned_ordinal, false) THEN
            RAISE EXCEPTION 'load unit requires increasing unsettled segment ordinals' USING ERRCODE = '55000';
        END IF;
        ordinals := array_append(ordinals, assigned_ordinal);
    END LOOP;

    SELECT array_agg(ordinal ORDER BY ordinal) INTO expected FROM public.loader_segments
    WHERE shard_id = p_shard AND flush_ns IS NULL AND ordinal <= ordinals[cardinality(ordinals)];
    IF ordinals IS DISTINCT FROM expected THEN
        RAISE EXCEPTION 'load unit must start at the first unsettled claim' USING ERRCODE = '55000';
    END IF;

    INSERT INTO public.loader_units
        (shard_id, first_ordinal, snapshot_version, retention, segment_request, original_rows)
    VALUES (p_shard, ordinals[1], p_snapshot, p_retention, p_segments, rows_total);
    INSERT INTO public.loader_unit_segments
        (ordinal, shard_id, first_ordinal, wire_sha256, original_rows, flush_ns, closed)
    SELECT ordinals[item.position], p_shard, ordinals[1],
        entry.wire_sha256, entry.original_rows, entry.flush_ns, entry.closed
    FROM jsonb_array_elements(p_segments) WITH ORDINALITY AS item(spec, position)
    CROSS JOIN LATERAL jsonb_to_record(item.spec) AS entry(
        wire_sha256 text, original_rows integer, flush_ns bigint, closed boolean);

    -- Compare trailers against the starting floor and each predecessor in the unit.
    IF EXISTS (
        SELECT FROM (
            SELECT member.flush_ns, member.closed, claim.segment_no, stream.claimed_through,
                lag(member.flush_ns, 1, stream.flush_floor_ns) OVER (
                    PARTITION BY claim.gateway_id, claim.boot_id ORDER BY claim.segment_no) AS prior_flush
            FROM public.loader_unit_segments AS member
            JOIN public.loader_segments AS claim USING (ordinal)
            JOIN public.loader_streams AS stream ON (stream.shard_id, stream.gateway_id, stream.boot_id)
                = (claim.shard_id, claim.gateway_id, claim.boot_id)
            WHERE member.shard_id = p_shard AND member.first_ordinal = ordinals[1]
        ) AS trailer
        WHERE trailer.flush_ns < trailer.prior_flush
            OR (trailer.closed AND trailer.segment_no <> trailer.claimed_through)
    ) THEN
        RAISE EXCEPTION 'pinned trailer violates its stream floor or close' USING ERRCODE = '55000';
    END IF;
    RETURN ordinals[1];
END;
$$;

-- Internal CAS shared by the remaining protocol transitions.
CREATE FUNCTION public.loader_lock_unit(p_shard integer, p_epoch bigint, p_first bigint)
    RETURNS public.loader_units LANGUAGE plpgsql SET search_path = pg_catalog
AS $$
DECLARE
    active public.loader_units;
BEGIN
    PERFORM public.loader_lock_lease(p_shard, p_epoch);
    SELECT * INTO active FROM public.loader_units WHERE shard_id = p_shard AND settled_at IS NULL;
    IF NOT FOUND OR active.first_ordinal IS DISTINCT FROM p_first THEN
        RAISE EXCEPTION 'load unit is no longer active' USING ERRCODE = '55000';
    END IF;
    RETURN active;
END;
$$;

CREATE FUNCTION public.loader_select_unit_batches(p_shard integer, p_epoch bigint, p_first bigint,
    p_batches jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    active public.loader_units := public.loader_lock_unit(p_shard, p_epoch, p_first);
    segment public.loader_unit_segments;
    batch record;
    previous_ordinal bigint := 0;
    position_expected integer := 0;
    segments_rows integer := 0;
    selected boolean;
    selection boolean[] := '{}';
BEGIN
    IF active.batch_request IS NOT NULL THEN
        IF p_batches IS DISTINCT FROM active.batch_request THEN
            RAISE EXCEPTION 'batch inventory is immutable' USING ERRCODE = '55000';
        END IF;
        RETURN active.batch_selection;
    END IF;
    IF jsonb_typeof(p_batches) IS DISTINCT FROM 'array' THEN
        RAISE EXCEPTION 'batch inventory must be an array' USING ERRCODE = '22023';
    END IF;
    IF EXISTS (
        SELECT FROM public.loader_unit_segments AS member
        LEFT JOIN (
            SELECT (value->>0)::bigint AS ordinal, sum((value->>4)::integer) AS rows
            FROM jsonb_array_elements(p_batches) GROUP BY 1
        ) AS inventory USING (ordinal)
        WHERE member.shard_id = p_shard AND member.first_ordinal = p_first
            AND member.original_rows <> coalesce(inventory.rows, 0)
    ) THEN
        RAISE EXCEPTION 'batch inventory does not cover the original positions' USING ERRCODE = '22023';
    END IF;
    FOR batch IN
        SELECT (value->>0)::bigint AS ordinal, (value->>1)::integer AS batch_position,
            (value->>2)::bigint AS project_id, value->>3 AS batch_id, (value->>4)::integer AS rows
        FROM jsonb_array_elements(p_batches) WITH ORDINALITY ORDER BY ordinality
    LOOP
        IF batch.ordinal IS NULL OR batch.ordinal < previous_ordinal THEN
            RAISE EXCEPTION 'batch inventory must be in ordinal order' USING ERRCODE = '22023';
        END IF;
        IF batch.ordinal <> previous_ordinal THEN
            SELECT * INTO STRICT segment FROM public.loader_unit_segments
            WHERE ordinal = batch.ordinal AND (shard_id, first_ordinal) = (p_shard, p_first);
            position_expected := 0;
            segments_rows := 0;
            previous_ordinal := batch.ordinal;
        END IF;
        IF batch.batch_position IS DISTINCT FROM position_expected OR batch.rows IS NULL
            OR batch.rows < 0 OR batch.rows > segment.original_rows - segments_rows
            OR NOT coalesce(active.retention ? batch.project_id::text, false) THEN
            RAISE EXCEPTION 'batch boundary or pinned project policy is invalid' USING ERRCODE = '22023';
        END IF;
        INSERT INTO public.batches_seen (project_id, batch_id, ordinal, batch_position)
        VALUES (batch.project_id, batch.batch_id, batch.ordinal, batch.batch_position)
        ON CONFLICT (project_id, batch_id) DO NOTHING;
        SELECT (owner.ordinal, owner.batch_position) = (batch.ordinal, batch.batch_position)
        INTO STRICT selected FROM public.batches_seen AS owner
        WHERE (owner.project_id, owner.batch_id) = (batch.project_id, batch.batch_id);
        selection := array_append(selection, selected);
        segments_rows := segments_rows + batch.rows;
        position_expected := position_expected + 1;
    END LOOP;
    UPDATE public.loader_units SET batch_request = p_batches, batch_selection = to_jsonb(selection)
    WHERE (shard_id, first_ordinal) = (p_shard, p_first);
    RETURN to_jsonb(selection);
END;
$$;

CREATE FUNCTION public.loader_prepare_unit(p_shard integer, p_epoch bigint, p_first bigint,
    p_target text, p_rows jsonb, p_drops jsonb) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    active public.loader_units := public.loader_lock_unit(p_shard, p_epoch, p_first);
    prepared_hash bytea;
    dropped bigint;
    duplicate_rows bigint;
BEGIN
    IF p_target IS NULL OR btrim(p_target) = '' OR jsonb_typeof(p_rows) IS DISTINCT FROM 'array'
        OR jsonb_typeof(p_drops) IS DISTINCT FROM 'array' OR jsonb_array_length(p_drops) <> 5 THEN
        RAISE EXCEPTION 'preparation requires a target, planned rows and five drop counts' USING ERRCODE = '22023';
    END IF;
    prepared_hash := sha256(convert_to(p_rows::text, 'UTF8'));
    IF active.manifest_hash IS NOT NULL THEN
        IF (prepared_hash, p_drops, p_target)
                IS DISTINCT FROM (active.manifest_hash, active.drop_counts, active.target_incarnation) THEN
            RAISE EXCEPTION 'prepared payload, drops and target are immutable' USING ERRCODE = '55000';
        END IF;
        RETURN;
    END IF;
    IF active.batch_selection IS NULL THEN
        RAISE EXCEPTION 'select batches before preparing the manifest' USING ERRCODE = '55000';
    END IF;
    IF EXISTS (SELECT FROM jsonb_array_elements_text(p_drops) AS counts(count)
        WHERE count IS NULL OR count COLLATE "C" !~ '^(0|[1-9][0-9]{0,5})$') THEN
        RAISE EXCEPTION 'invalid drop count' USING ERRCODE = '22023';
    END IF;
    SELECT sum(count::integer) INTO dropped FROM jsonb_array_elements_text(p_drops) AS counts(count);
    SELECT coalesce(sum((value->>4)::integer), 0) INTO duplicate_rows
    FROM jsonb_array_elements(active.batch_request) WITH ORDINALITY
    WHERE active.batch_selection->((ordinality - 1)::integer) = 'false'::jsonb;
    IF (p_drops->>0)::bigint <> duplicate_rows OR dropped + jsonb_array_length(p_rows) <> active.original_rows THEN
        RAISE EXCEPTION 'plan must account for every original record position' USING ERRCODE = '22023';
    END IF;

    WITH members AS (
        SELECT ordinal, flush_ns, sum(original_rows) OVER (ORDER BY ordinal) - original_rows AS starting_position
        FROM public.loader_unit_segments WHERE (shard_id, first_ordinal) = (p_shard, p_first)
    ), batches AS (
        SELECT (value->>0)::bigint AS ordinal, (value->>1)::integer AS batch_position,
            (value->>4)::integer AS rows, (value->>2)::bigint AS project_id, active.retention->>(value->>2) AS retention,
            active.batch_selection->((ordinality - 1)::integer) = 'true'::jsonb AS selected,
            sum((value->>4)::integer) OVER (PARTITION BY value->>0 ORDER BY ordinality) -
                (value->>4)::integer AS first_index
        FROM jsonb_array_elements(active.batch_request) WITH ORDINALITY
    ), input AS (
        SELECT (value->>0)::bigint AS ordinal, (value->>1)::integer AS record_index,
            (value->>2)::integer AS batch_position, (value->>3)::bigint AS ts,
            value->>4 AS log_payload, value->>5 AS event_payload,
            jsonb_typeof(value->4) AS log_type, jsonb_typeof(value->5) AS event_type
        FROM jsonb_array_elements(p_rows)
    ), planned AS (
        SELECT input.*, project_id, ts / 86400000000000 AS utc_day,
            (starting_position + record_index) / 50000 AS chunk,
            (input.ordinal::numeric * 16777216 + record_index) AS rec_seq
        FROM input JOIN members USING (ordinal) JOIN batches USING (ordinal, batch_position)
        WHERE selected AND record_index >= first_index AND record_index < first_index + rows
            AND ts >= flush_ns - least(retention::bigint, 90) * 86400000000000
            AND ts::numeric <= flush_ns::numeric + 86400000000000
        -- Keep Date and toMonday(DateTime64) within their common, unambiguous range.
        AND ts >= 4 * 86400000000000 AND ts / 86400000000000 <= 65535
        AND log_type = 'string' AND log_payload <> '' AND event_type IN ('null', 'string')
        AND (event_payload IS NULL OR event_payload <> '')
    ), parts AS (
        SELECT chunk, part.table_name, part.partition_day, rec_seq, ts, project_id, part.payload
        FROM planned CROSS JOIN LATERAL (VALUES
            ('logs', utc_day, log_payload),
            ('events', utc_day - (utc_day + 3) % 7, event_payload)
        ) AS part(table_name, partition_day, payload)
        WHERE part.payload IS NOT NULL
    )
    INSERT INTO public.loader_unit_parts
        (shard_id, first_ordinal, chunk, table_name, partition_day, rec_seqs, payloads)
    SELECT p_shard, p_first, chunk, table_name, partition_day,
        jsonb_agg(rec_seq::text ORDER BY rec_seq),
        jsonb_agg(jsonb_build_array(ts, project_id, payload) ORDER BY rec_seq)
    FROM parts GROUP BY chunk, table_name, partition_day;

    IF (SELECT coalesce(sum(jsonb_array_length(rec_seqs)), 0) FROM public.loader_unit_parts
        WHERE (shard_id, first_ordinal) = (p_shard, p_first) AND table_name = 'logs')
        <> jsonb_array_length(p_rows)
        OR EXISTS (
            SELECT FROM jsonb_array_elements(p_rows)
            GROUP BY (value->>0)::bigint, (value->>1)::integer HAVING count(*) > 1
        ) THEN
        RAISE EXCEPTION 'plan has duplicate, unselected or out-of-window identities' USING ERRCODE = '22023';
    END IF;

    UPDATE public.loader_units SET
        manifest_hash = prepared_hash, drop_counts = p_drops, target_incarnation = p_target
    WHERE (shard_id, first_ordinal) = (p_shard, p_first);
END;
$$;

CREATE FUNCTION public.loader_lock_prepared_unit(p_shard integer, p_epoch bigint, p_first bigint,
    p_target text) RETURNS void LANGUAGE plpgsql SET search_path = pg_catalog
AS $$
DECLARE
    active public.loader_units := public.loader_lock_unit(p_shard, p_epoch, p_first);
BEGIN
    IF active.manifest_hash IS NULL OR active.target_incarnation IS DISTINCT FROM p_target THEN
        RAISE EXCEPTION 'load unit has no prepared manifest for this target' USING ERRCODE = '55000';
    END IF;
END;
$$;

-- This check makes the PostgreSQL confirmation fresh. The insert path must still fence admission.
CREATE FUNCTION public.loader_check_unit_write(p_shard integer, p_epoch bigint, p_first bigint,
    p_target text, p_chunk integer, p_table text, p_partition integer) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
BEGIN
    PERFORM public.loader_lock_prepared_unit(p_shard, p_epoch, p_first, p_target);
    IF NOT EXISTS (SELECT FROM public.loader_unit_parts
        WHERE (shard_id, first_ordinal, chunk, table_name, partition_day)
            = (p_shard, p_first, p_chunk, p_table, p_partition))
        OR EXISTS (SELECT FROM public.loader_unit_marks
        WHERE (shard_id, first_ordinal, chunk, table_name) = (p_shard, p_first, p_chunk, p_table)) THEN
        RAISE EXCEPTION 'part is absent or its chunk and table are already marked' USING ERRCODE = '55000';
    END IF;
END;
$$;

-- Observations must come from the fenced authoritative target after outstanding writes settle.
CREATE FUNCTION public.loader_mark_unit_chunk(p_shard integer, p_epoch bigint, p_first bigint,
    p_target text, p_chunk integer, p_table text, p_observed jsonb) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    expected jsonb;
BEGIN
    PERFORM public.loader_lock_prepared_unit(p_shard, p_epoch, p_first, p_target);
    SELECT jsonb_object_agg(partition_day::text, rec_seqs) INTO expected
    FROM public.loader_unit_parts
    WHERE (shard_id, first_ordinal, chunk, table_name) = (p_shard, p_first, p_chunk, p_table);
    IF expected IS NULL OR expected IS DISTINCT FROM p_observed THEN
        RAISE EXCEPTION 'chunk evidence does not match exact partition membership' USING ERRCODE = '55000';
    END IF;
    INSERT INTO public.loader_unit_marks (shard_id, first_ordinal, chunk, table_name)
    VALUES (p_shard, p_first, p_chunk, p_table) ON CONFLICT DO NOTHING;
END;
$$;

CREATE FUNCTION public.loader_check_unit_finish(p_shard integer, p_epoch bigint, p_first bigint,
    p_target text) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
BEGIN
    PERFORM public.loader_lock_prepared_unit(p_shard, p_epoch, p_first, p_target);
    IF EXISTS (
        SELECT FROM public.loader_unit_parts AS part
        WHERE (part.shard_id, part.first_ordinal) = (p_shard, p_first)
            AND NOT EXISTS (SELECT FROM public.loader_unit_marks AS mark
                WHERE (mark.shard_id, mark.first_ordinal, mark.chunk, mark.table_name)
                    = (part.shard_id, part.first_ordinal, part.chunk, part.table_name))
    ) THEN
        RAISE EXCEPTION 'load unit has unmarked chunk tables' USING ERRCODE = '55000';
    END IF;
END;
$$;

-- Call from the finish transaction after its ledger, trailer and watermark updates.
CREATE FUNCTION public.loader_settle_unit(p_shard integer, p_epoch bigint, p_first bigint,
    p_target text) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    unit public.loader_units;
BEGIN
    PERFORM public.loader_lock_lease(p_shard, p_epoch);
    SELECT * INTO STRICT unit FROM public.loader_units WHERE (shard_id, first_ordinal) = (p_shard, p_first);
    IF unit.settled_at IS NOT NULL AND unit.target_incarnation = p_target THEN
        RETURN;
    END IF;
    PERFORM public.loader_check_unit_finish(p_shard, p_epoch, p_first, p_target);
    IF EXISTS (
        SELECT FROM public.loader_unit_segments AS member JOIN public.loader_segments AS claim USING (ordinal)
        WHERE (member.shard_id, member.first_ordinal) = (p_shard, p_first)
            AND (member.flush_ns, member.closed) IS DISTINCT FROM (claim.flush_ns, claim.closed)
    ) THEN
        RAISE EXCEPTION 'load unit still has unfinished segments' USING ERRCODE = '55000';
    END IF;
    UPDATE public.loader_units SET settled_at = clock_timestamp()
    WHERE (shard_id, first_ordinal) = (p_shard, p_first);
END;
$$;

REVOKE ALL ON public.loader_units, public.loader_unit_segments, public.batches_seen,
    public.loader_unit_parts, public.loader_unit_marks FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION
    public.loader_pin_unit(integer, bigint, bigint, jsonb, jsonb),
    public.loader_lock_unit(integer, bigint, bigint),
    public.loader_select_unit_batches(integer, bigint, bigint, jsonb),
    public.loader_prepare_unit(integer, bigint, bigint, text, jsonb, jsonb),
    public.loader_lock_prepared_unit(integer, bigint, bigint, text),
    public.loader_check_unit_write(integer, bigint, bigint, text, integer, text, integer),
    public.loader_mark_unit_chunk(integer, bigint, bigint, text, integer, text, jsonb),
    public.loader_check_unit_finish(integer, bigint, bigint, text),
    public.loader_settle_unit(integer, bigint, bigint, text) FROM PUBLIC;

DO $$
BEGIN
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'bind_loader') THEN
        GRANT SELECT (shard_id, first_ordinal, snapshot_version, retention, original_rows, drop_counts,
            target_incarnation, settled_at) ON public.loader_units TO bind_loader;
        GRANT SELECT ON public.loader_unit_segments, public.loader_unit_parts, public.loader_unit_marks TO bind_loader;
        GRANT EXECUTE ON FUNCTION
            public.loader_pin_unit(integer, bigint, bigint, jsonb, jsonb),
            public.loader_select_unit_batches(integer, bigint, bigint, jsonb),
            public.loader_prepare_unit(integer, bigint, bigint, text, jsonb, jsonb),
            public.loader_check_unit_write(integer, bigint, bigint, text, integer, text, integer),
            public.loader_mark_unit_chunk(integer, bigint, bigint, text, integer, text, jsonb),
            public.loader_check_unit_finish(integer, bigint, bigint, text),
            public.loader_settle_unit(integer, bigint, bigint, text) TO bind_loader;
    END IF;
END;
$$;
