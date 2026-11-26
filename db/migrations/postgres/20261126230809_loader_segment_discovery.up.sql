CREATE TABLE public.loader_unclaimed_segments (
    shard_id integer,
    gateway_id text,
    boot_id text,
    segment_no bigint CHECK (segment_no > 0),
    discovered_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (shard_id, gateway_id, boot_id, segment_no),
    FOREIGN KEY (shard_id, gateway_id, boot_id)
        REFERENCES public.loader_streams (shard_id, gateway_id, boot_id)
);

CREATE INDEX loader_unclaimed_segments_age_idx
    ON public.loader_unclaimed_segments (shard_id, discovered_at);

CREATE FUNCTION public.loader_observe_segments(p_shard integer, p_epoch bigint, p_gateway text,
    p_boot text, p_positions bigint[]) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
BEGIN
    PERFORM public.loader_lock_lease(p_shard, p_epoch);
    INSERT INTO public.loader_unclaimed_segments (shard_id, gateway_id, boot_id, segment_no)
    SELECT p_shard, p_gateway, p_boot, position
    FROM unnest(p_positions) AS slot(position)
    JOIN public.loader_streams AS stream
        ON (stream.shard_id, stream.gateway_id, stream.boot_id) = (p_shard, p_gateway, p_boot)
    WHERE stream.retirement_kind IS NULL AND position > stream.claimed_through
    ON CONFLICT (shard_id, gateway_id, boot_id, segment_no) DO NOTHING;
END;
$$;

CREATE FUNCTION public.loader_remove_claimed_observation() RETURNS trigger
    LANGUAGE plpgsql SET search_path = pg_catalog
AS $$
BEGIN
    DELETE FROM public.loader_unclaimed_segments
    WHERE (shard_id, gateway_id, boot_id, segment_no) =
        (NEW.shard_id, NEW.gateway_id, NEW.boot_id, NEW.segment_no);
    RETURN NULL;
END;
$$;

CREATE TRIGGER loader_remove_claimed_observation
    AFTER INSERT ON public.loader_segments
    FOR EACH ROW EXECUTE FUNCTION public.loader_remove_claimed_observation();

REVOKE ALL ON public.loader_unclaimed_segments FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.loader_observe_segments(integer, bigint, text, text, bigint[]),
    public.loader_remove_claimed_observation() FROM PUBLIC;

DO $$
BEGIN
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'bind_loader') THEN
        GRANT EXECUTE ON FUNCTION public.loader_observe_segments(integer, bigint, text, text, bigint[])
            TO bind_loader;
    END IF;
END;
$$;
