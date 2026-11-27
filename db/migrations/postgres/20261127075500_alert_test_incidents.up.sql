CREATE TABLE public.alert_test_incidents (
    project_id bigint NOT NULL,
    id uuid NOT NULL DEFAULT gen_random_uuid(),
    request_id uuid NOT NULL,
    rule_id text COLLATE "C" NOT NULL,
    rule_version bigint NOT NULL,
    severity text NOT NULL CHECK (severity IN ('info', 'warning', 'critical')),
    opened_at timestamptz NOT NULL,
    resolved_after timestamptz NOT NULL CHECK (resolved_after = opened_at + interval '5 minutes'),
    requested_by uuid NOT NULL,
    PRIMARY KEY (project_id, id),
    UNIQUE (project_id, request_id),
    FOREIGN KEY (project_id, rule_id, rule_version) REFERENCES public.alert_rule_versions ON DELETE CASCADE
);

CREATE INDEX alert_test_incidents_history ON public.alert_test_incidents (project_id, opened_at DESC, id DESC);

ALTER TABLE public.alert_test_incidents ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.alert_test_incidents FORCE ROW LEVEL SECURITY;
CREATE POLICY alert_test_incident_scope ON public.alert_test_incidents
    USING (project_id = (SELECT public.event_visibility_project()));
REVOKE ALL ON public.alert_test_incidents FROM PUBLIC;
GRANT SELECT ON public.alert_test_incidents TO bind_api;

-- Only the history reader combines live and test incidents. Evaluation and
-- dashboard annotations continue to use the live incident tables.
CREATE VIEW public.alert_incident_history WITH (security_invoker = true) AS
    SELECT live.*, false AS is_test FROM public.incidents AS live
    UNION ALL
    SELECT project_id, id, rule_id, rule_version, NULL::text COLLATE "C", severity,
        NULL::numeric, NULL::numeric, opened_at, opened_at,
        CASE WHEN resolved_after <= statement_timestamp() THEN resolved_after END,
        NULL::timestamptz, NULL::uuid, 0, false, NULL::timestamptz, NULL::timestamptz,
        CASE WHEN resolved_after <= statement_timestamp() THEN 2::bigint ELSE 1::bigint END, true
    FROM public.alert_test_incidents;

CREATE VIEW public.alert_incident_event_history WITH (security_invoker = true) AS
    SELECT live.* FROM public.incident_events AS live
    UNION ALL
    SELECT test.project_id, test.id, event.sequence, event.kind, event.occurred_at,
        test.rule_version, NULL::text COLLATE "C", NULL::jsonb, NULL::numeric,
        CASE WHEN event.sequence = 1 THEN test.requested_by END, NULL::uuid, 'none'::text
    FROM public.alert_test_incidents AS test
    CROSS JOIN LATERAL (VALUES
        (1::bigint, 'firing'::text, test.opened_at),
        (2::bigint, 'resolved'::text, test.resolved_after)
    ) AS event(sequence, kind, occurred_at)
    WHERE event.sequence = 1 OR test.resolved_after <= statement_timestamp();

GRANT SELECT ON public.alert_incident_history, public.alert_incident_event_history TO bind_api;

CREATE FUNCTION public.alert_fire_test_incident(
    p_project bigint, p_rule text, p_expected bigint, p_request uuid, p_user uuid
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    current_version bigint;
    rule_spec jsonb;
    receipt public.alert_test_incidents%ROWTYPE;
    opened timestamptz;
    decision text;
    selection jsonb;
    target jsonb;
    outcome jsonb;
BEGIN
    IF p_project IS NULL OR p_project IS DISTINCT FROM public.event_visibility_project() THEN
        RETURN jsonb_build_object('status', 'project_not_found');
    END IF;
    IF public.alert_incident_can_edit(p_project, p_user) IS DISTINCT FROM true THEN
        RETURN jsonb_build_object('status', 'alert_edit_denied');
    END IF;
    IF p_rule IS NULL OR p_request IS NULL OR p_expected IS NULL OR p_expected <= 0
        OR p_request = '00000000-0000-0000-0000-000000000000'::uuid THEN
        RETURN jsonb_build_object('status', 'invalid_test_incident');
    END IF;

    PERFORM public.alert_incident_lock_epoch(p_project);
    SELECT snapshot.decision INTO decision FROM public.deletion_read_snapshot(p_project) AS snapshot;
    IF decision IS NULL OR decision = 'project_deleted' THEN
        RETURN jsonb_build_object('status', 'project_not_found');
    ELSIF decision <> 'exclude_records' THEN
        RETURN jsonb_build_object('status', 'alert_incidents_unavailable');
    END IF;

    PERFORM pg_advisory_xact_lock(hashtextextended(p_project::text || ':' || p_request::text, 59421128));
    SELECT * INTO receipt FROM public.alert_test_incidents
    WHERE (project_id, request_id) = (p_project, p_request);
    IF FOUND THEN
        IF (receipt.rule_id, receipt.rule_version, receipt.requested_by) IS DISTINCT FROM
            (p_rule, p_expected, p_user) THEN
            RETURN jsonb_build_object('status', 'test_request_conflict');
        END IF;
        RETURN jsonb_build_object('status', 'ok', 'incident_id', receipt.id);
    END IF;

    SELECT rule.head_version, version.spec INTO current_version, rule_spec
    FROM public.alert_rules AS rule
    JOIN public.alert_rule_versions AS version
      ON (version.project_id, version.rule_id, version.version) = (rule.project_id, rule.id, rule.head_version)
    WHERE (rule.project_id, rule.id) = (p_project, p_rule)
    FOR SHARE OF rule;
    IF rule_spec IS NULL THEN
        RETURN jsonb_build_object('status', 'alert_not_found');
    ELSIF current_version <> p_expected THEN
        RETURN jsonb_build_object('status', 'alert_head_conflict');
    END IF;

    selection := public.notification_channel_select(p_project, rule_spec->>'severity',
        coalesce(rule_spec->'channels', '[]'::jsonb));
    IF selection->>'status' IS DISTINCT FROM 'selected' THEN
        RETURN jsonb_build_object('status', 'alert_incidents_unavailable');
    END IF;
    opened := clock_timestamp();
    INSERT INTO public.alert_test_incidents
        (project_id, request_id, rule_id, rule_version, severity, opened_at, resolved_after, requested_by)
    VALUES (p_project, p_request, p_rule, p_expected, rule_spec->>'severity',
        opened, opened + interval '5 minutes', p_user)
    RETURNING * INTO receipt;
    FOR target IN SELECT value FROM jsonb_array_elements(selection->'targets') LOOP
        outcome := public.notification_outbox_enqueue(p_project, receipt.id, target->>'channel_id',
            target->>'transport', 'test', 1, jsonb_build_object('test', true,
              'incident_id', receipt.id, 'rule_id', p_rule, 'rule_version', p_expected::text));
        IF coalesce(outcome->>'status', '') NOT IN ('enqueued', 'duplicate') THEN
            RAISE EXCEPTION 'test notification could not be enqueued' USING ERRCODE = '55000';
        END IF;
    END LOOP;
    INSERT INTO public.audit_log (org_id, project_id, actor_type, actor_id, action, target_type, target_id, metadata)
    VALUES (nullif(current_setting('bind.org_id', true), '')::uuid, p_project, 'user', p_user::text,
        'alert_rule.test_fire', 'alert_rule', p_rule,
        jsonb_build_object('version', p_expected::text, 'incident_id', receipt.id));
    RETURN jsonb_build_object('status', 'ok', 'incident_id', receipt.id);
END;
$$;

REVOKE ALL ON FUNCTION public.alert_fire_test_incident(bigint, text, bigint, uuid, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.alert_fire_test_incident(bigint, text, bigint, uuid, uuid) TO bind_api;

ALTER FUNCTION public.alert_prune_incident_history(bigint) RENAME TO alert_prune_live_incident_history;
REVOKE EXECUTE ON FUNCTION public.alert_prune_live_incident_history(bigint) FROM bind_worker;

CREATE FUNCTION public.alert_prune_incident_history(p_project bigint) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
BEGIN
    IF NOT public.alert_prune_live_incident_history(p_project) THEN
        RETURN false;
    END IF;
    DELETE FROM public.alert_test_incidents
    WHERE project_id = p_project AND resolved_after < public.alert_incident_retention_cutoff();
    RETURN true;
END;
$$;

REVOKE ALL ON FUNCTION public.alert_prune_incident_history(bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.alert_prune_incident_history(bigint) TO bind_worker;
