CREATE TABLE public.loader_shards (
    shard_id integer PRIMARY KEY CHECK (shard_id >= 0),
    watermark_ns bigint NOT NULL DEFAULT 0 CHECK (watermark_ns >= 0),
    lease_epoch bigint NOT NULL DEFAULT 0 CHECK (lease_epoch >= 0),
    lease_holder text,
    lease_until timestamptz,
    CHECK (
        (lease_epoch = 0 AND lease_holder IS NULL AND lease_until IS NULL)
        OR (lease_epoch > 0 AND lease_holder IS NOT NULL AND lease_until IS NOT NULL)
    )
);

CREATE TABLE public.loader_streams (
    shard_id integer REFERENCES public.loader_shards (shard_id),
    gateway_id text CHECK (gateway_id <> '' AND gateway_id !~ '[/[:cntrl:]]' AND gateway_id NOT IN ('.', '..')),
    boot_id text CHECK (boot_id <> '' AND boot_id !~ '[/[:cntrl:]]' AND boot_id NOT IN ('.', '..')),
    initial_flush_ns bigint NOT NULL CHECK (initial_flush_ns >= 0),
    claimed_through bigint NOT NULL DEFAULT 0,
    loaded_through bigint NOT NULL DEFAULT 0 CHECK (loaded_through >= 0),
    flush_floor_ns bigint NOT NULL CHECK (flush_floor_ns >= initial_flush_ns),
    closed_segment_no bigint,
    retirement_kind text CHECK (retirement_kind IN ('clean', 'terminal')),
    terminal_evidence text CHECK (btrim(terminal_evidence) <> ''),
    PRIMARY KEY (shard_id, gateway_id, boot_id),
    CHECK (loaded_through <= claimed_through),
    CHECK (closed_segment_no IS NULL OR (closed_segment_no > 0 AND closed_segment_no = loaded_through
        AND loaded_through = claimed_through)),
    CHECK ((retirement_kind IS NOT DISTINCT FROM 'terminal') = (terminal_evidence IS NOT NULL)),
    CHECK (retirement_kind IS NULL OR loaded_through = claimed_through),
    CHECK (retirement_kind IS DISTINCT FROM 'clean' OR closed_segment_no IS NOT NULL)
);

CREATE INDEX loader_streams_open_floor_idx
    ON public.loader_streams (shard_id, flush_floor_ns) WHERE retirement_kind IS NULL;

CREATE SEQUENCE public.loader_segment_ordinal AS bigint MINVALUE 1 MAXVALUE 1099511627775 NO CYCLE;

CREATE TABLE public.loader_segments (
    shard_id integer,
    gateway_id text,
    boot_id text,
    segment_no bigint CHECK (segment_no > 0),
    ordinal bigint UNIQUE NOT NULL CHECK (ordinal BETWEEN 1 AND 1099511627775),
    flush_ns bigint CHECK (flush_ns >= 0),
    closed boolean NOT NULL DEFAULT false CHECK (NOT closed OR flush_ns IS NOT NULL),
    PRIMARY KEY (shard_id, gateway_id, boot_id, segment_no),
    FOREIGN KEY (shard_id, gateway_id, boot_id) REFERENCES public.loader_streams (shard_id, gateway_id, boot_id)
);

CREATE INDEX loader_segments_pending_idx
    ON public.loader_segments (shard_id, ordinal) WHERE flush_ns IS NULL;

-- Every state transition for one shard holds this same row lock until commit.
CREATE FUNCTION public.loader_lock_lease(p_shard integer, p_epoch bigint) RETURNS public.loader_shards
    LANGUAGE plpgsql SET search_path = pg_catalog
AS $$
DECLARE
    shard public.loader_shards;
BEGIN
    SELECT * INTO shard FROM public.loader_shards WHERE shard_id = p_shard FOR UPDATE;
    IF NOT FOUND OR p_epoch IS DISTINCT FROM shard.lease_epoch
        OR shard.lease_until IS NULL OR shard.lease_until <= clock_timestamp() THEN
        RAISE EXCEPTION 'loader lease is stale or expired for shard %', p_shard USING ERRCODE = '55000';
    END IF;
    RETURN shard;
END;
$$;

CREATE FUNCTION public.loader_publish_watermark(p_shard integer) RETURNS void
    LANGUAGE sql SET search_path = pg_catalog
AS $$
    -- With no open streams, min is NULL and PostgreSQL's greatest keeps the published value.
    UPDATE public.loader_shards
    SET watermark_ns = greatest(watermark_ns, (
        SELECT min(flush_floor_ns) FROM public.loader_streams
        WHERE shard_id = p_shard AND retirement_kind IS NULL
    ))
    WHERE shard_id = p_shard;
$$;

CREATE FUNCTION public.loader_register_stream(p_shard integer, p_gateway text, p_boot text) RETURNS bigint
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    published_ns bigint;
    stream public.loader_streams;
    bound_ns bigint;
BEGIN
    INSERT INTO public.loader_shards (shard_id) VALUES (p_shard) ON CONFLICT DO NOTHING;
    SELECT watermark_ns INTO STRICT published_ns
    FROM public.loader_shards WHERE shard_id = p_shard FOR UPDATE;

    SELECT * INTO stream FROM public.loader_streams
    WHERE (shard_id, gateway_id, boot_id) = (p_shard, p_gateway, p_boot);
    IF FOUND THEN
        IF stream.retirement_kind IS NOT NULL OR stream.closed_segment_no IS NOT NULL THEN
            RAISE EXCEPTION 'cannot register a closed loader stream' USING ERRCODE = '55000';
        END IF;
        RETURN stream.initial_flush_ns;
    END IF;

    bound_ns := greatest(published_ns, (extract(epoch FROM clock_timestamp()) * 1000000000)::bigint);
    INSERT INTO public.loader_streams (shard_id, gateway_id, boot_id, initial_flush_ns, flush_floor_ns)
    VALUES (p_shard, p_gateway, p_boot, bound_ns, bound_ns);
    PERFORM public.loader_publish_watermark(p_shard);
    RETURN bound_ns;
END;
$$;

-- A holder names one process incarnation. A retry while its lease is live returns the same epoch.
CREATE FUNCTION public.loader_acquire_lease(p_shard integer, p_holder text, p_ttl_ms integer) RETURNS bigint
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    shard public.loader_shards;
    acquired_at timestamptz;
    epoch bigint;
BEGIN
    IF p_holder IS NULL OR btrim(p_holder) = '' OR p_ttl_ms IS NULL OR p_ttl_ms <= 0 THEN
        RAISE EXCEPTION 'lease requires a holder and a positive TTL' USING ERRCODE = '22023';
    END IF;
    INSERT INTO public.loader_shards (shard_id) VALUES (p_shard) ON CONFLICT DO NOTHING;
    SELECT * INTO STRICT shard FROM public.loader_shards WHERE shard_id = p_shard FOR UPDATE;
    acquired_at := clock_timestamp();
    IF shard.lease_until > acquired_at THEN
        IF shard.lease_holder = p_holder THEN
            RETURN shard.lease_epoch;
        END IF;
        RETURN NULL;
    END IF;
    UPDATE public.loader_shards
    SET lease_epoch = lease_epoch + 1,
        lease_holder = p_holder,
        lease_until = acquired_at + p_ttl_ms * interval '1 millisecond'
    WHERE shard_id = p_shard
    RETURNING lease_epoch INTO epoch;
    RETURN epoch;
END;
$$;

CREATE FUNCTION public.loader_renew_lease(p_shard integer, p_epoch bigint, p_holder text, p_ttl_ms integer)
    RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    shard public.loader_shards;
BEGIN
    IF p_ttl_ms IS NULL OR p_ttl_ms <= 0 THEN
        RAISE EXCEPTION 'lease renewal requires a positive TTL' USING ERRCODE = '22023';
    END IF;
    shard := public.loader_lock_lease(p_shard, p_epoch);
    IF p_holder IS DISTINCT FROM shard.lease_holder THEN
        RAISE EXCEPTION 'loader lease holder mismatch for shard %', p_shard USING ERRCODE = '55000';
    END IF;
    UPDATE public.loader_shards
    SET lease_until = greatest(lease_until, clock_timestamp() + p_ttl_ms * interval '1 millisecond')
    WHERE shard_id = p_shard;
END;
$$;

CREATE FUNCTION public.loader_claim_segment(p_shard integer, p_epoch bigint, p_gateway text, p_boot text,
    p_segment_no bigint) RETURNS bigint
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    stream public.loader_streams;
    assigned_ordinal bigint;
BEGIN
    PERFORM public.loader_lock_lease(p_shard, p_epoch);
    SELECT * INTO STRICT stream FROM public.loader_streams
    WHERE (shard_id, gateway_id, boot_id) = (p_shard, p_gateway, p_boot);

    SELECT ordinal INTO assigned_ordinal FROM public.loader_segments
    WHERE (shard_id, gateway_id, boot_id, segment_no) = (p_shard, p_gateway, p_boot, p_segment_no);
    IF FOUND THEN
        RETURN assigned_ordinal;
    END IF;
    IF stream.retirement_kind IS NOT NULL OR stream.closed_segment_no IS NOT NULL THEN
        RAISE EXCEPTION 'cannot claim a new segment in a closed loader stream' USING ERRCODE = '55000';
    END IF;
    IF p_segment_no IS NULL OR p_segment_no <= 0 THEN
        RAISE EXCEPTION 'segment number must be positive' USING ERRCODE = '22023';
    END IF;
    IF p_segment_no - 1 <> stream.claimed_through THEN
        RAISE EXCEPTION 'segment claim would skip a stream position' USING ERRCODE = '55000';
    END IF;

    assigned_ordinal := nextval('public.loader_segment_ordinal');
    INSERT INTO public.loader_segments (shard_id, gateway_id, boot_id, segment_no, ordinal)
    VALUES (p_shard, p_gateway, p_boot, p_segment_no, assigned_ordinal);
    UPDATE public.loader_streams SET claimed_through = p_segment_no
    WHERE (shard_id, gateway_id, boot_id) = (p_shard, p_gateway, p_boot);
    RETURN assigned_ordinal;
END;
$$;

-- Call inside the finish transaction after the caller has established the segment is loaded.
CREATE FUNCTION public.loader_mark_segment_loaded(p_shard integer, p_epoch bigint, p_ordinal bigint,
    p_flush_ns bigint, p_closed boolean) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    segment public.loader_segments;
    stream public.loader_streams;
BEGIN
    PERFORM public.loader_lock_lease(p_shard, p_epoch);
    SELECT * INTO STRICT segment FROM public.loader_segments WHERE ordinal = p_ordinal AND shard_id = p_shard;

    IF segment.flush_ns IS NOT NULL THEN
        IF p_flush_ns IS DISTINCT FROM segment.flush_ns OR p_closed IS DISTINCT FROM segment.closed THEN
            RAISE EXCEPTION 'loaded segment metadata is immutable' USING ERRCODE = '55000';
        END IF;
        RETURN;
    END IF;

    SELECT * INTO STRICT stream FROM public.loader_streams
    WHERE (shard_id, gateway_id, boot_id) = (p_shard, segment.gateway_id, segment.boot_id);
    IF p_flush_ns IS NULL OR p_flush_ns < stream.flush_floor_ns OR p_closed IS NULL THEN
        RAISE EXCEPTION 'segment trailer violates the stream flush-time floor or is incomplete'
            USING ERRCODE = '22023';
    END IF;
    IF segment.segment_no - 1 <> stream.loaded_through THEN
        RAISE EXCEPTION 'cannot load a segment before its predecessors' USING ERRCODE = '55000';
    END IF;
    IF p_closed AND segment.segment_no <> stream.claimed_through THEN
        RAISE EXCEPTION 'closed trailer contradicts later claims in this stream' USING ERRCODE = '55000';
    END IF;

    UPDATE public.loader_segments SET flush_ns = p_flush_ns, closed = p_closed WHERE ordinal = p_ordinal;
    UPDATE public.loader_streams
    SET loaded_through = segment.segment_no,
        flush_floor_ns = p_flush_ns,
        closed_segment_no = CASE WHEN p_closed THEN segment.segment_no END
    WHERE (shard_id, gateway_id, boot_id) = (p_shard, segment.gateway_id, segment.boot_id);
    PERFORM public.loader_publish_watermark(p_shard);
END;
$$;

-- Terminal evidence must attest to a provider fence, settled PUTs, and the final listing.
-- Zero is the final position of a terminal stream that published no objects.
CREATE FUNCTION public.loader_retire_stream(p_shard integer, p_epoch bigint, p_gateway text, p_boot text,
    p_last_segment_no bigint, p_kind text, p_evidence text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    stream public.loader_streams;
BEGIN
    PERFORM public.loader_lock_lease(p_shard, p_epoch);
    SELECT * INTO STRICT stream FROM public.loader_streams
    WHERE (shard_id, gateway_id, boot_id) = (p_shard, p_gateway, p_boot);

    IF p_kind IS NULL OR p_kind NOT IN ('clean', 'terminal') OR p_last_segment_no IS NULL
        OR (p_kind = 'terminal' AND coalesce(btrim(p_evidence), '') = '')
        OR (p_kind = 'clean' AND p_evidence IS NOT NULL) THEN
        RAISE EXCEPTION 'retirement requires explicit clean or terminal evidence' USING ERRCODE = '22023';
    END IF;
    IF p_last_segment_no <> stream.loaded_through OR stream.claimed_through <> stream.loaded_through THEN
        RAISE EXCEPTION 'the final stream prefix is not fully loaded' USING ERRCODE = '55000';
    END IF;
    IF p_kind = 'clean' AND p_last_segment_no IS DISTINCT FROM stream.closed_segment_no THEN
        RAISE EXCEPTION 'clean retirement requires the loaded closed trailer' USING ERRCODE = '55000';
    END IF;
    IF stream.retirement_kind IS NOT NULL THEN
        IF (p_kind, p_evidence) IS DISTINCT FROM (stream.retirement_kind, stream.terminal_evidence) THEN
            RAISE EXCEPTION 'stream retirement evidence is immutable' USING ERRCODE = '55000';
        END IF;
        RETURN;
    END IF;

    UPDATE public.loader_streams SET retirement_kind = p_kind, terminal_evidence = p_evidence
    WHERE (shard_id, gateway_id, boot_id) = (p_shard, p_gateway, p_boot);
    PERFORM public.loader_publish_watermark(p_shard);
END;
$$;

REVOKE ALL ON public.loader_shards, public.loader_streams, public.loader_segments,
    public.loader_segment_ordinal FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION
    public.loader_lock_lease(integer, bigint),
    public.loader_publish_watermark(integer),
    public.loader_register_stream(integer, text, text),
    public.loader_acquire_lease(integer, text, integer),
    public.loader_renew_lease(integer, bigint, text, integer),
    public.loader_claim_segment(integer, bigint, text, text, bigint),
    public.loader_mark_segment_loaded(integer, bigint, bigint, bigint, boolean),
    public.loader_retire_stream(integer, bigint, text, text, bigint, text, text)
FROM PUBLIC;

-- Deployment provisions service roles before migrations. Clean databases can apply the schema independently.
DO $$
BEGIN
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'bind_gateway') THEN
        GRANT EXECUTE ON FUNCTION public.loader_register_stream(integer, text, text) TO bind_gateway;
    END IF;
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'bind_loader') THEN
        GRANT SELECT (shard_id, watermark_ns) ON public.loader_shards TO bind_loader;
        GRANT SELECT ON public.loader_streams, public.loader_segments TO bind_loader;
        GRANT EXECUTE ON FUNCTION
            public.loader_acquire_lease(integer, text, integer),
            public.loader_renew_lease(integer, bigint, text, integer),
            public.loader_claim_segment(integer, bigint, text, text, bigint),
            public.loader_mark_segment_loaded(integer, bigint, bigint, bigint, boolean),
            public.loader_retire_stream(integer, bigint, text, text, bigint, text, text)
        TO bind_loader;
    END IF;
END;
$$;
