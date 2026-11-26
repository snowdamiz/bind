-- Provision as the loader metadata schema owner after load_finish.
-- The registry/policy publisher inserts a complete immutable snapshot in one row.
CREATE TABLE public.loader_raw_snapshots (
    version bigint PRIMARY KEY CHECK (version >= 0),
    projects jsonb NOT NULL CHECK (jsonb_typeof(projects) = 'object')
);

-- The project deletion authority owns these rows. A missing row stops loading.
CREATE TABLE public.loader_raw_project_states (
    project_id bigint PRIMARY KEY CHECK (project_id BETWEEN 1 AND 4294967295),
    deleted boolean NOT NULL
);

CREATE FUNCTION public.loader_pin_raw_unit(p_shard integer, p_epoch bigint, p_projects jsonb, p_segments jsonb)
RETURNS bigint LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    target uuid;
    snapshot public.loader_raw_snapshots;
    first bigint;
    policy jsonb;
BEGIN
    SELECT mapping.incarnation INTO target
    FROM public.loader_write_shards AS mapping JOIN public.loader_write_targets AS route USING (incarnation)
    WHERE mapping.shard_id = p_shard AND NOT route.frozen AND route.qualification IS NOT NULL
    FOR SHARE OF mapping, route;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'loader has no qualified target for shard %', p_shard USING ERRCODE = '55000';
    END IF;

    SELECT * INTO snapshot FROM public.loader_raw_snapshots ORDER BY version DESC LIMIT 1;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'loader has no published registry and retention snapshot' USING ERRCODE = '55000';
    END IF;
    IF EXISTS (
        SELECT FROM jsonb_array_elements_text(p_projects) AS ids(project)
        LEFT JOIN public.loader_raw_project_states AS live ON live.project_id = ids.project::bigint
        WHERE snapshot.projects->project->'registry_empty' IS DISTINCT FROM 'true'::jsonb
           OR jsonb_typeof(snapshot.projects->project->'logs_retention_days') IS DISTINCT FROM 'number'
           OR live.project_id IS NULL
    ) THEN
        RAISE EXCEPTION 'loader needs an empty registry, retention and deletion state for every source project'
            USING ERRCODE = '55000';
    END IF;
    SELECT coalesce(jsonb_object_agg(project, snapshot.projects->project->'logs_retention_days'), '{}'::jsonb)
    INTO policy FROM jsonb_array_elements_text(p_projects) AS ids(project);

    first := public.loader_pin_unit(p_shard, p_epoch, snapshot.version, policy, p_segments);
    UPDATE public.loader_units AS unit SET target_incarnation = target::text
    WHERE (unit.shard_id, unit.first_ordinal) = (p_shard, first)
        AND (unit.target_incarnation IS NULL OR unit.target_incarnation = target::text);
    IF NOT FOUND THEN
        RAISE EXCEPTION 'load unit target differs from the qualified shard mapping' USING ERRCODE = '55000';
    END IF;
    RETURN first;
END;
$$;

CREATE FUNCTION public.loader_lock_raw_project_states(p_projects bigint[])
RETURNS TABLE(project_id bigint, deleted boolean)
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog
AS $$
    SELECT state.project_id, state.deleted
    FROM public.loader_raw_project_states AS state WHERE state.project_id = ANY(p_projects)
    ORDER BY state.project_id FOR SHARE
$$;

REVOKE ALL ON public.loader_raw_snapshots, public.loader_raw_project_states FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.loader_pin_raw_unit(integer, bigint, jsonb, jsonb),
    public.loader_lock_raw_project_states(bigint[]) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.loader_pin_raw_unit(integer, bigint, jsonb, jsonb),
    public.loader_lock_raw_project_states(bigint[]) TO bind_loader;
