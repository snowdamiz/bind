CREATE FUNCTION public.chat_logs_retention_days(p_project bigint)
RETURNS TABLE (days integer)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
    WITH policy AS (
        SELECT snapshot.projects->p_project::text->'logs_retention_days' AS value
        FROM public.loader_raw_snapshots AS snapshot
        ORDER BY snapshot.version DESC LIMIT 1
    ), parsed AS (
        SELECT CASE WHEN jsonb_typeof(value) = 'number'
            AND value::text COLLATE "C" ~ '^[1-9][0-9]{0,4}$'
            THEN value::text::integer END AS days
        FROM policy
    )
    SELECT parsed.days FROM parsed
    WHERE parsed.days BETWEEN 1 AND 65535
      AND p_project = (SELECT public.event_visibility_project())
      AND EXISTS (
        SELECT FROM public.projects AS project
        JOIN public.memberships AS member ON member.org_id = project.org_id
        WHERE project.id = p_project
          AND member.user_id = nullif(current_setting('bind.user_id', true), '')::uuid
          AND (project.access = 'org' OR member.role IN ('owner', 'admin'))
      )
      AND EXISTS (
        SELECT FROM public.deletion_read_snapshot(p_project)
        WHERE decision = 'exclude_records'
      )
$$;

REVOKE ALL ON FUNCTION public.chat_logs_retention_days(bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.chat_logs_retention_days(bigint) TO bind_api;
