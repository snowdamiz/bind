CREATE OR REPLACE FUNCTION public.dashboard_set_autoplay(p_project bigint, p_user uuid, p_mode public.dashboard_autoplay)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
    IF p_mode IS NULL OR NOT public.dashboard_run_lock_project(p_project) THEN
        RETURN false;
    END IF;
    PERFORM FROM public.memberships
        WHERE org_id = nullif(current_setting('bind.org_id', true), '')::uuid
          AND user_id = p_user AND role IN ('owner', 'admin') FOR SHARE;
    IF NOT FOUND OR NOT EXISTS (
        SELECT FROM public.field_stats_lock_deletion_snapshot(p_project) WHERE decision = 'exclude_records'
    ) THEN
        RETURN false;
    END IF;
    IF p_mode = 'automatic' AND NOT EXISTS (
        SELECT FROM public.dashboard_run_settings WHERE project_id = p_project
    ) THEN
        RETURN true;
    END IF;
    INSERT INTO public.dashboard_run_settings AS settings (project_id, autoplay, epoch)
        VALUES (p_project, p_mode, 1)
        ON CONFLICT (project_id) DO UPDATE SET autoplay = EXCLUDED.autoplay, epoch = settings.epoch + 1
        WHERE settings.autoplay <> EXCLUDED.autoplay;
    RETURN true;
END;
$$;

DROP FUNCTION public.dashboard_update_autonomy(bigint, uuid, bigint, public.dashboard_autoplay, inet, text);
DROP FUNCTION public.dashboard_read_autonomy(bigint, uuid);
