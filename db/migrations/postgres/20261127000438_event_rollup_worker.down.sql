-- Refuse to discard reservations while a write might still be in flight.
LOCK TABLE public.event_rollup_write_attempts IN ACCESS EXCLUSIVE MODE;
DO $$
BEGIN
    IF EXISTS (SELECT FROM public.event_rollup_write_attempts) THEN
        RAISE EXCEPTION 'settle all event rollup write attempts before reverting the migration';
    END IF;
END;
$$;
REVOKE SELECT (shard_id, watermark_ns) ON public.loader_shards FROM bind_worker;
DROP FUNCTION public.event_release_rollup_write(bigint, bigint, text, public.event_rollup_minute, uuid);
DROP FUNCTION public.event_reserve_rollup_write(bigint, bigint, text, public.event_rollup_minute, text);
DROP FUNCTION public.event_stage_rollup_minute(bigint, public.event_rollup_minute, jsonb);
DROP TABLE public.event_rollup_write_attempts;
