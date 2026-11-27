CREATE FUNCTION public.dashboard_publish_user_revert(
    p_project bigint, p_expected bigint, p_target bigint, p_snapshot jsonb, p_changes jsonb,
    p_client inet, p_agent text
) RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    actor uuid := nullif(current_setting('bind.user_id', true), '')::uuid;
    organization uuid := nullif(current_setting('bind.org_id', true), '')::uuid;
    published bigint;
BEGIN
    IF NOT public.dashboard_user_can_edit(p_project, actor) THEN
        RAISE EXCEPTION 'dashboard edit denied' USING ERRCODE = '42501';
    END IF;
    published := public.dashboard_publish_revision(
        p_project, p_expected, p_snapshot, 'user', actor::text, 'revert',
        'Reverted dashboard revision ' || p_target::text || '.', p_changes, 0, p_target
    );
    INSERT INTO public.audit_log (
        org_id, project_id, actor_type, actor_id, action, target_type, target_id,
        client_address, user_agent, metadata
    ) VALUES (
        organization, p_project, 'user', actor::text, 'dashboard.revert', 'dashboard_revision',
        p_target::text, p_client, left(p_agent, 1024),
        jsonb_build_object('published_revision', published::text, 'base_revision', p_expected::text)
    );
    RETURN published;
END;
$$;

REVOKE ALL ON FUNCTION public.dashboard_publish_user_revert(bigint, bigint, bigint, jsonb, jsonb, inet, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.dashboard_publish_user_revert(bigint, bigint, bigint, jsonb, jsonb, inet, text) TO bind_api;
