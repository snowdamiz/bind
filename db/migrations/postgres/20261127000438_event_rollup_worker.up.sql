-- Keep the write reservation across worker and PostgreSQL session loss.
-- No lease or expiry can prove that a ClickHouse request has settled.
CREATE TABLE public.event_rollup_write_attempts (
    project_id bigint NOT NULL,
    event_id bigint NOT NULL CHECK (event_id > 0),
    env text NOT NULL CHECK (octet_length(env) <= 1024),
    minute public.event_rollup_minute NOT NULL,
    attempt uuid NOT NULL DEFAULT gen_random_uuid(),
    endpoint text NOT NULL,
    PRIMARY KEY (project_id, event_id, env, minute)
);

CREATE FUNCTION public.event_stage_rollup_minute(
    p_project bigint, p_minute public.event_rollup_minute, p_buckets jsonb
) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    staged integer;
BEGIN
    IF p_project IS NULL OR p_project IS DISTINCT FROM public.event_visibility_project() THEN
        RAISE EXCEPTION 'rollup staging requires matching project and organization scopes' USING ERRCODE = '42501';
    END IF;
    IF p_buckets IS NULL OR jsonb_typeof(p_buckets) <> 'array' OR jsonb_array_length(p_buckets) > 1024 THEN
        RAISE EXCEPTION 'initial rollup minute exceeds the 1024 bucket budget' USING ERRCODE = '22023';
    END IF;
    IF EXISTS (
        SELECT FROM jsonb_to_recordset(p_buckets) AS bucket(event_id bigint, env_hex text)
        WHERE event_id IS NULL OR event_id <= 0 OR env_hex IS NULL OR length(env_hex) > 2048
    ) THEN
        RAISE EXCEPTION 'invalid initial rollup bucket' USING ERRCODE = '22023';
    END IF;

    -- Serialize staging with generation publication. Staging must leave a
    -- backlog the current visibility reader can still load.
    PERFORM public.event_lock_visibility_project(p_project);
    INSERT INTO public.rollup_dirty(project_id, event_id, env, minute)
    SELECT p_project, event_id, convert_from(decode(env_hex, 'hex'), 'UTF8') AS env, p_minute
    FROM jsonb_to_recordset(p_buckets) AS bucket(event_id bigint, env_hex text)
    ORDER BY event_id, env
    ON CONFLICT (project_id, event_id, env, minute) DO NOTHING;
    GET DIAGNOSTICS staged = ROW_COUNT;
    IF (SELECT count(*) FROM (
        SELECT FROM public.rollup_dirty WHERE project_id = p_project LIMIT 1025
    ) AS backlog) > 1024 THEN
        RAISE EXCEPTION 'drain dirty rollups before staging this minute' USING ERRCODE = '54000';
    END IF;
    RETURN staged;
END;
$$;

CREATE FUNCTION public.event_reserve_rollup_write(
    p_project bigint, p_event bigint, p_env text, p_minute public.event_rollup_minute, p_endpoint text
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    reservation uuid;
BEGIN
    IF p_project IS NULL OR p_project IS DISTINCT FROM public.event_visibility_project() THEN
        RAISE EXCEPTION 'rollup reservation requires matching project and organization scopes' USING ERRCODE = '42501';
    END IF;

    INSERT INTO public.event_rollup_write_attempts(project_id, event_id, env, minute, endpoint)
    VALUES (p_project, p_event, p_env, p_minute, p_endpoint)
    ON CONFLICT (project_id, event_id, env, minute) DO NOTHING
    RETURNING attempt INTO reservation;
    RETURN reservation;
END;
$$;

CREATE FUNCTION public.event_release_rollup_write(
    p_project bigint, p_event bigint, p_env text, p_minute public.event_rollup_minute, p_attempt uuid
) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
BEGIN
    IF p_project IS NULL OR p_project IS DISTINCT FROM public.event_visibility_project() THEN
        RAISE EXCEPTION 'rollup release requires matching project and organization scopes' USING ERRCODE = '42501';
    END IF;

    DELETE FROM public.event_rollup_write_attempts
    WHERE (project_id, event_id, env, minute, attempt) = (p_project, p_event, p_env, p_minute, p_attempt);
    RETURN FOUND;
END;
$$;

REVOKE ALL ON FUNCTION public.event_stage_rollup_minute(bigint, public.event_rollup_minute, jsonb),
    public.event_reserve_rollup_write(bigint, bigint, text, public.event_rollup_minute, text),
    public.event_release_rollup_write(bigint, bigint, text, public.event_rollup_minute, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.event_stage_rollup_minute(bigint, public.event_rollup_minute, jsonb),
    public.event_reserve_rollup_write(bigint, bigint, text, public.event_rollup_minute, text),
    public.event_release_rollup_write(bigint, bigint, text, public.event_rollup_minute, uuid) TO bind_worker;
GRANT SELECT (shard_id, watermark_ns) ON public.loader_shards TO bind_worker;
