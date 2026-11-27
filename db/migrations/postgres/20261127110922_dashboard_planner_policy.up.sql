CREATE FUNCTION public.dashboard_planner_processing_enabled(p_project bigint) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
    SELECT coalesce(setting.enabled, true)
    FROM public.deletion_project_epochs AS authority
    LEFT JOIN public.project_model_processing AS setting ON setting.project_id = authority.project_id
    WHERE authority.project_id = p_project
      AND authority.org_id = nullif(current_setting('bind.org_id', true), '')::uuid
      AND authority.project_id = public.event_visibility_project()
      AND public.gateway_accepts_project_keys(p_project)
$$;

REVOKE ALL ON FUNCTION public.dashboard_planner_processing_enabled(bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.dashboard_planner_processing_enabled(bigint) TO bind_worker;
