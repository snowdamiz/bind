CREATE OR REPLACE FUNCTION public.dashboard_publish_user_revert(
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

CREATE OR REPLACE FUNCTION public.dashboard_read_suppressions(p_project bigint)
RETURNS TABLE(candidate_key text, expires_at_unix bigint)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
    SELECT suppression.candidate_key, floor(extract(epoch FROM suppression.expires_at))::bigint
    FROM public.dashboard_suppressions AS suppression
    WHERE suppression.project_id = p_project AND p_project = public.event_visibility_project()
      AND suppression.expires_at > statement_timestamp()
      AND EXISTS (SELECT FROM public.deletion_read_snapshot(p_project) WHERE decision = 'exclude_records')
    ORDER BY suppression.candidate_key
$$;

DROP TRIGGER dashboard_capture_manual_deletions ON public.dashboard_changelog;
DROP FUNCTION public.dashboard_capture_manual_deletions();
DROP FUNCTION public.dashboard_capture_reverted_changes(bigint, bigint, bigint);
DROP FUNCTION public.dashboard_publish_agent_revision(bigint, bigint, uuid, uuid, jsonb, text, jsonb, integer, jsonb);
DROP FUNCTION public.dashboard_suppression_nodes(jsonb);
DROP FUNCTION public.dashboard_read_negative_signals(bigint);
DROP TABLE public.dashboard_rename_suppressions, public.dashboard_archetype_suppressions,
    public.dashboard_revision_suppression_metadata;

-- Recover dismissal deadlines for keys that also acquired a permanent suppression.
ALTER TABLE public.dashboard_suppressions NO FORCE ROW LEVEL SECURITY;
ALTER TABLE public.dashboard_suggestions NO FORCE ROW LEVEL SECURITY;
WITH permanent AS (
    DELETE FROM public.dashboard_suppressions WHERE expires_at = 'infinity'
    RETURNING project_id, candidate_key
)
INSERT INTO public.dashboard_suppressions(project_id, candidate_key, expires_at)
SELECT permanent.project_id, permanent.candidate_key, max(suggestion.decided_at) + interval '2160 hours'
FROM permanent JOIN public.dashboard_suggestions AS suggestion USING (project_id)
WHERE suggestion.status = 'dismissed' AND permanent.candidate_key = ANY(suggestion.candidate_keys)
GROUP BY permanent.project_id, permanent.candidate_key;
ALTER TABLE public.dashboard_suggestions FORCE ROW LEVEL SECURITY;
ALTER TABLE public.dashboard_suppressions FORCE ROW LEVEL SECURITY;
