DO $$
BEGIN
    IF EXISTS (SELECT FROM public.loader_units WHERE snapshot_kind = 'registry') THEN
        RAISE EXCEPTION 'registry-backed loader receipts require their saved snapshot source';
    END IF;
END;
$$;

DROP FUNCTION public.loader_pin_registry_unit(integer, bigint, jsonb, jsonb, jsonb);

CREATE OR REPLACE FUNCTION public.loader_pin_unit(p_shard integer, p_epoch bigint, p_snapshot bigint,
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

DROP FUNCTION public.loader_pin_unit(integer, bigint, bigint, jsonb, jsonb, text, jsonb);
DROP TABLE public.loader_hosted_release_authority, public.loader_hosted_project_policy;
ALTER TABLE public.loader_units DROP CONSTRAINT loader_units_snapshot_source,
    DROP COLUMN hosted_authority, DROP COLUMN snapshot_kind;
