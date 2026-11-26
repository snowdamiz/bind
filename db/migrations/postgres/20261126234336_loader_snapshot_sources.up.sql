ALTER TABLE public.loader_units
    ADD COLUMN snapshot_kind text NOT NULL DEFAULT 'raw_only',
    ADD COLUMN hosted_authority jsonb,
    ADD CONSTRAINT loader_units_snapshot_source CHECK (
        (snapshot_kind = 'raw_only' AND hosted_authority IS NULL) OR
        (snapshot_kind = 'registry' AND snapshot_version > 0 AND hosted_authority IS NOT NULL
            AND jsonb_typeof(hosted_authority) = 'object')
    );

-- Owned by the policy and release authority. Loader and ingest roles cannot set these decisions.
CREATE TABLE public.loader_hosted_project_policy (
    project_id bigint PRIMARY KEY REFERENCES public.projects (id) ON DELETE CASCADE,
    default_field_policy boolean NOT NULL,
    no_repo boolean NOT NULL
);

-- A row means the service's release is known. A missing template mapping is unresolved.
CREATE TABLE public.loader_hosted_release_authority (
    project_id bigint REFERENCES public.loader_hosted_project_policy (project_id) ON DELETE CASCADE,
    service text,
    release text,
    parser_versions jsonb NOT NULL CHECK (jsonb_typeof(parser_versions) = 'object'),
    PRIMARY KEY (project_id, service, release)
);

CREATE FUNCTION public.loader_pin_unit(p_shard integer, p_epoch bigint, p_snapshot bigint,
    p_retention jsonb, p_segments jsonb, p_kind text, p_authority jsonb) RETURNS bigint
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
        IF (active.snapshot_kind, active.snapshot_version, active.retention,
                active.segment_request, active.hosted_authority)
                IS NOT DISTINCT FROM (p_kind, p_snapshot, p_retention, p_segments, p_authority) THEN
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
    IF p_snapshot < (SELECT snapshot_version FROM public.loader_units
        WHERE shard_id = p_shard AND snapshot_kind = p_kind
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
        (shard_id, first_ordinal, snapshot_version, retention, segment_request, original_rows,
         snapshot_kind, hosted_authority)
    VALUES (p_shard, ordinals[1], p_snapshot, p_retention, p_segments, rows_total, p_kind, p_authority);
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

CREATE OR REPLACE FUNCTION public.loader_pin_unit(p_shard integer, p_epoch bigint, p_snapshot bigint,
    p_retention jsonb, p_segments jsonb) RETURNS bigint
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog
AS $$
    SELECT public.loader_pin_unit(p_shard, p_epoch, p_snapshot, p_retention, p_segments, 'raw_only', NULL)
$$;

CREATE FUNCTION public.loader_pin_registry_unit(p_shard integer, p_epoch bigint, p_projects jsonb,
    p_segments jsonb, p_release_keys jsonb) RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    target uuid;
    observed_version bigint;
    retention jsonb;
    authority jsonb;
    complete boolean;
    first bigint;
BEGIN
    SELECT mapping.incarnation INTO target
    FROM public.loader_write_shards AS mapping JOIN public.loader_write_targets AS route USING (incarnation)
    WHERE mapping.shard_id = p_shard AND NOT route.frozen AND route.qualification IS NOT NULL
    FOR SHARE OF mapping, route;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'loader has no qualified target for shard %', p_shard USING ERRCODE = '55000';
    END IF;

    -- One observation supplies the global pin and all mutable inputs to this receipt.
    WITH raw_policy AS (
        SELECT snapshot.projects FROM public.loader_raw_snapshots AS snapshot ORDER BY snapshot.version DESC LIMIT 1
    ), keys AS (
        SELECT DISTINCT input.project_id, input.service, input.release
        FROM jsonb_to_recordset(p_release_keys) AS input(project_id bigint, service text, release text)
    ), project_inputs AS (
        SELECT project, raw_policy.projects->project->'logs_retention_days' AS days,
            live.project_id IS NOT NULL AS has_deletion_state,
            CASE WHEN policy.project_id IS NOT NULL THEN jsonb_build_object(
                'default_field_policy', policy.default_field_policy,
                'no_repo', policy.no_repo,
                'releases', coalesce((
                    SELECT jsonb_agg(jsonb_build_array(release.service, release.release, release.parser_versions)
                        ORDER BY release.service COLLATE "C", release.release COLLATE "C")
                    FROM keys JOIN public.loader_hosted_release_authority AS release USING (project_id, service, release)
                    WHERE release.project_id = policy.project_id
                ), '[]'::jsonb)
            ) END AS hosted
        FROM jsonb_array_elements_text(p_projects) AS ids(project)
        LEFT JOIN raw_policy ON true
        LEFT JOIN public.loader_raw_project_states AS live ON live.project_id = project::bigint
        LEFT JOIN public.loader_hosted_project_policy AS policy ON policy.project_id = project::bigint
    )
    SELECT clock.version, inputs.retention, inputs.authority, inputs.complete
    INTO STRICT observed_version, retention, authority, complete
    FROM public.registry_snapshot_clock AS clock CROSS JOIN LATERAL (
        SELECT coalesce(jsonb_object_agg(project, days), '{}'::jsonb) AS retention,
            coalesce(jsonb_object_agg(project, hosted) FILTER (WHERE hosted IS NOT NULL), '{}'::jsonb) AS authority,
            coalesce(bool_and(has_deletion_state AND jsonb_typeof(days) IS NOT DISTINCT FROM 'number'), true) AS complete
        FROM project_inputs
    ) AS inputs
    WHERE clock.singleton;
    IF NOT complete THEN
        RAISE EXCEPTION 'loader needs retention and deletion state for every source project' USING ERRCODE = '55000';
    END IF;

    first := public.loader_pin_unit(p_shard, p_epoch, observed_version, retention, p_segments, 'registry', authority);
    UPDATE public.loader_units AS unit SET target_incarnation = target::text
    WHERE (unit.shard_id, unit.first_ordinal) = (p_shard, first)
        AND (unit.target_incarnation IS NULL OR unit.target_incarnation = target::text);
    IF NOT FOUND THEN
        RAISE EXCEPTION 'load unit target differs from the qualified shard mapping' USING ERRCODE = '55000';
    END IF;
    RETURN first;
END;
$$;

REVOKE ALL ON public.loader_hosted_project_policy, public.loader_hosted_release_authority FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.loader_pin_unit(integer, bigint, bigint, jsonb, jsonb, text, jsonb),
    public.loader_pin_registry_unit(integer, bigint, jsonb, jsonb, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.loader_pin_registry_unit(integer, bigint, jsonb, jsonb, jsonb) TO bind_loader;
GRANT SELECT (snapshot_kind, hosted_authority) ON public.loader_units TO bind_loader;
