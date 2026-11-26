CREATE FUNCTION public.loader_confirm_lease(p_shard integer, p_holder text) RETURNS bigint
    LANGUAGE sql VOLATILE SECURITY DEFINER SET search_path = pg_catalog
AS $$
    SELECT greatest(0, floor(extract(epoch FROM (lease_until - clock_timestamp())) * 1000000000))::bigint
    FROM public.loader_shards WHERE shard_id = p_shard AND lease_holder = p_holder;
$$;

REVOKE EXECUTE ON FUNCTION public.loader_confirm_lease(integer, text) FROM PUBLIC;

DO $$
BEGIN
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'bind_loader') THEN
        GRANT EXECUTE ON FUNCTION public.loader_confirm_lease(integer, text) TO bind_loader;
    END IF;
END;
$$;
