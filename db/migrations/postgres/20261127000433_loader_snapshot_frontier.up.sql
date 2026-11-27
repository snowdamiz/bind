CREATE INDEX loader_units_registry_frontier_idx
    ON public.loader_units (shard_id, snapshot_version, first_ordinal)
    WHERE snapshot_kind = 'registry';

CREATE FUNCTION public.loader_snapshot_frontier(p_shard integer, p_version bigint)
RETURNS TABLE (first_rec_seq numeric, lower_units_settled boolean)
    LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
AS $$
    SELECT frontier.first_ordinal::numeric * 16777216,
        NOT EXISTS (
            SELECT FROM public.loader_units AS lower_unit
            WHERE lower_unit.shard_id = p_shard AND lower_unit.first_ordinal < frontier.first_ordinal
                AND lower_unit.settled_at IS NULL
        )
    FROM (
        -- Registry pins are nondecreasing within each shard in claim order.
        -- The saved pin covers skipped versions even when the unit is a heartbeat.
        SELECT unit.first_ordinal FROM public.loader_units AS unit
        WHERE unit.shard_id = p_shard AND unit.snapshot_kind = 'registry'
            AND p_version > 0 AND unit.snapshot_version >= p_version
        ORDER BY unit.snapshot_version, unit.first_ordinal LIMIT 1
    ) AS frontier
$$;

REVOKE EXECUTE ON FUNCTION public.loader_snapshot_frontier(integer, bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.loader_snapshot_frontier(integer, bigint) TO bind_loader;
DO $$
BEGIN
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'bind_worker') THEN
        GRANT EXECUTE ON FUNCTION public.loader_snapshot_frontier(integer, bigint) TO bind_worker;
    END IF;
END;
$$;
