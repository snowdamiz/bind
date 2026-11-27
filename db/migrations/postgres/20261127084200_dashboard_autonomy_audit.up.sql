CREATE FUNCTION public.dashboard_read_autonomy(p_project bigint, p_user uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
    member_role text;
    journal record;
    policy public.dashboard_run_settings%ROWTYPE;
BEGIN
    SELECT member.role INTO member_role
    FROM public.projects AS project JOIN public.memberships AS member ON member.org_id = project.org_id
    WHERE project.id = p_project AND project.id = public.event_visibility_project()
      AND member.user_id = p_user AND (project.access = 'org' OR member.role IN ('owner', 'admin'));
    IF NOT FOUND THEN
        RETURN '{"status":"not_found"}';
    END IF;
    SELECT * INTO journal FROM public.field_stats_lock_deletion_snapshot(p_project);
    IF NOT FOUND OR journal.decision <> 'exclude_records' THEN
        RETURN jsonb_build_object('status', CASE WHEN journal.decision = 'project_deleted'
            THEN 'not_found' ELSE 'unavailable' END);
    END IF;
    SELECT * INTO policy FROM public.dashboard_run_settings WHERE project_id = p_project;
    RETURN jsonb_build_object('status', 'ok', 'mode', coalesce(policy.autoplay, 'automatic'),
        'version', coalesce(policy.epoch, 0)::text, 'can_edit', member_role IN ('owner', 'admin'));
END;
$$;

CREATE FUNCTION public.dashboard_update_autonomy(p_project bigint, p_user uuid, p_expected bigint,
    p_mode public.dashboard_autoplay, p_client inet, p_agent text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
    organization uuid := nullif(current_setting('bind.org_id', true), '')::uuid;
    journal record;
    before_mode public.dashboard_autoplay;
    before_epoch bigint;
    next_epoch bigint;
BEGIN
    IF NOT public.dashboard_run_lock_project(p_project) THEN
        RETURN '{"status":"not_found"}';
    END IF;
    PERFORM FROM public.memberships WHERE org_id = organization AND user_id = p_user
        AND role IN ('owner', 'admin') FOR SHARE;
    IF NOT FOUND THEN
        RETURN '{"status":"denied"}';
    END IF;
    SELECT * INTO journal FROM public.field_stats_lock_deletion_snapshot(p_project);
    IF NOT FOUND OR journal.decision <> 'exclude_records' THEN
        RETURN jsonb_build_object('status', CASE WHEN journal.decision = 'project_deleted'
            THEN 'not_found' ELSE 'unavailable' END);
    END IF;
    SELECT autoplay, epoch INTO before_mode, before_epoch FROM public.dashboard_run_settings
        WHERE project_id = p_project;
    before_mode := coalesce(before_mode, 'automatic');
    before_epoch := coalesce(before_epoch, 0);
    IF p_mode IS NULL OR p_expected < 0 THEN
        RETURN '{"status":"invalid"}';
    END IF;
    IF p_expected IS NOT NULL AND p_expected <> before_epoch THEN
        RETURN '{"status":"stale"}';
    END IF;
    IF p_mode = before_mode THEN
        RETURN jsonb_build_object('status', 'ok', 'mode', p_mode, 'version', before_epoch::text, 'can_edit', true);
    END IF;
    INSERT INTO public.dashboard_run_settings AS policy (project_id, autoplay, epoch)
        VALUES (p_project, p_mode, before_epoch + 1)
        ON CONFLICT (project_id) DO UPDATE SET autoplay = EXCLUDED.autoplay, epoch = EXCLUDED.epoch
        RETURNING policy.epoch INTO next_epoch;
    INSERT INTO public.audit_log (org_id, project_id, actor_type, actor_id, action, target_type, target_id,
        client_address, user_agent, metadata)
    VALUES (organization, p_project, 'user', p_user::text, 'dashboard.autonomy.update',
        'project_setting', 'dashboard_autonomy', p_client, left(p_agent, 1024),
        jsonb_build_object('previous', before_mode, 'mode', p_mode, 'version', next_epoch::text));
    RETURN jsonb_build_object('status', 'ok', 'mode', p_mode, 'version', next_epoch::text, 'can_edit', true);
END;
$$;

CREATE OR REPLACE FUNCTION public.dashboard_set_autoplay(p_project bigint, p_user uuid, p_mode public.dashboard_autoplay)
RETURNS boolean LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog AS $$
    SELECT public.dashboard_update_autonomy(p_project, p_user, NULL, p_mode, NULL, NULL) ->> 'status' = 'ok'
$$;

REVOKE ALL ON FUNCTION public.dashboard_read_autonomy(bigint, uuid),
    public.dashboard_update_autonomy(bigint, uuid, bigint, public.dashboard_autoplay, inet, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.dashboard_read_autonomy(bigint, uuid),
    public.dashboard_update_autonomy(bigint, uuid, bigint, public.dashboard_autoplay, inet, text) TO bind_api;
