CREATE FUNCTION public.loader_registry_snapshot(p_project bigint, p_as_of bigint, p_cached_bundle bigint)
RETURNS TABLE(bundle_version bigint, bundle_json text)
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path = pg_catalog
AS $$
BEGIN
    IF p_project IS NULL OR p_project NOT BETWEEN 1 AND 4294967295
        OR p_project IS DISTINCT FROM nullif(current_setting('bind.project_id', true), '')::bigint
        OR NOT row_security_active('public.registry_project_snapshots'::regclass)
    THEN
        RAISE EXCEPTION 'registry snapshot read requires matching project scope under RLS'
            USING ERRCODE = '42501';
    END IF;

    IF NOT EXISTS (SELECT FROM public.registry_snapshots AS pin WHERE pin.version = p_as_of) THEN
        RAISE EXCEPTION 'registry snapshot % is unavailable', p_as_of USING ERRCODE = 'P0002';
    END IF;

    SELECT snapshot.snapshot_version INTO bundle_version
    FROM public.registry_project_snapshots AS snapshot
    WHERE snapshot.project_id = p_project AND snapshot.snapshot_version <= p_as_of
    ORDER BY snapshot.snapshot_version DESC LIMIT 1;

    IF bundle_version IS NOT NULL AND bundle_version IS DISTINCT FROM p_cached_bundle THEN
        SELECT snapshot.bundle::text INTO STRICT bundle_json
        FROM public.registry_project_snapshots AS snapshot
        WHERE (snapshot.project_id, snapshot.snapshot_version) = (p_project, bundle_version);
    END IF;
    RETURN NEXT;
END;
$$;

REVOKE EXECUTE ON FUNCTION public.loader_registry_snapshot(bigint, bigint, bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.loader_registry_snapshot(bigint, bigint, bigint) TO bind_loader;
