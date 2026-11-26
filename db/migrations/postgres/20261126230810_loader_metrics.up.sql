CREATE INDEX loader_units_completion_rate_idx
    ON public.loader_units (shard_id, first_finished_at) INCLUDE (log_rows, event_rows)
    WHERE first_finished_at IS NOT NULL;

CREATE FUNCTION public.loader_metrics(p_shard integer)
    RETURNS TABLE (lag_seconds numeric, log_rows_per_second numeric, event_rows_per_second numeric,
        oldest_unclaimed_segment_age_seconds numeric)
    LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
AS $$
    SELECT
        round(greatest(0, extract(epoch FROM statement_timestamp()) - (
            SELECT watermark_ns / 1000000000.0 FROM public.loader_shards WHERE shard_id = p_shard
                AND EXISTS (SELECT 1 FROM public.loader_streams
                    WHERE shard_id = p_shard AND retirement_kind IS NULL)
        )), 6),
        round(coalesce(sum(log_rows), 0) / 60.0, 6),
        round(coalesce(sum(event_rows), 0) / 60.0, 6),
        round(greatest(0, extract(epoch FROM statement_timestamp() - (
            SELECT min(discovered_at) FROM public.loader_unclaimed_segments WHERE shard_id = p_shard
        ))), 6)
    FROM public.loader_units
    WHERE shard_id = p_shard AND first_finished_at > statement_timestamp() - interval '60 seconds'
        AND first_finished_at <= statement_timestamp();
$$;

REVOKE EXECUTE ON FUNCTION public.loader_metrics(integer) FROM PUBLIC;

DO $$
BEGIN
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'bind_loader') THEN
        GRANT EXECUTE ON FUNCTION public.loader_metrics(integer) TO bind_loader;
    END IF;
END;
$$;
