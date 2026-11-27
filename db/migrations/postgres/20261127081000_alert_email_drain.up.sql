CREATE FUNCTION public.notification_alert_email_prepare(p_project bigint, p_key text, p_lease uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    denial text := public.notification_outbox_project_denial(p_project);
    msg public.notification_outbox%ROWTYPE;
    route text;
    destination jsonb;
    source record;
    display jsonb;
BEGIN
    IF denial IS NOT NULL THEN
        RETURN jsonb_build_object('status', denial);
    END IF;
    SELECT * INTO msg FROM public.notification_outbox
    WHERE (project_id, message_key, lease_token) = (p_project, p_key, p_lease)
      AND lease_expires_at > clock_timestamp();
    IF NOT FOUND THEN
        RETURN '{"status":"stale_lease"}'::jsonb;
    END IF;
    IF msg.authorized_at IS NOT NULL THEN
        RETURN '{"status":"already_authorized"}'::jsonb;
    END IF;
    SELECT transport INTO route FROM public.notification_outbox_channels
    WHERE (project_id, channel_id) = (p_project, msg.channel_id);
    IF route IS DISTINCT FROM 'email' THEN
        RETURN '{"status":"unsupported_transport"}'::jsonb;
    END IF;
    destination := public.notification_channel_lookup(p_project, msg.channel_id, route);
    IF destination->>'status' IS DISTINCT FROM 'active' THEN
        RETURN destination;
    END IF;

    IF msg.kind = 'test' THEN
        SELECT test.rule_id, test.rule_version, test.severity, test.opened_at AS started_at,
               test.opened_at AS occurred_at, NULL::numeric AS value
        INTO source
        FROM public.alert_test_incidents AS test
        WHERE (test.project_id, test.id) = (p_project, msg.source_id) AND msg.sequence = 1
          AND msg.payload @> jsonb_build_object('test', true, 'incident_id', test.id,
              'rule_id', test.rule_id, 'rule_version', test.rule_version::text);
    ELSIF msg.kind IN ('firing', 'resolved', 'renotify') THEN
        SELECT incident.rule_id, event.rule_version, incident.severity,
               coalesce(opening.occurred_at, incident.opened_at) AS started_at,
               event.occurred_at, event.value
        INTO source
        FROM public.incident_events AS event
        JOIN public.incidents AS incident
          ON (incident.project_id, incident.id) = (event.project_id, event.incident_id)
        LEFT JOIN LATERAL (
            SELECT prior.occurred_at FROM public.incident_events AS prior
            WHERE (prior.project_id, prior.incident_id) = (event.project_id, event.incident_id)
              AND prior.sequence <= event.sequence AND prior.kind IN ('firing', 'reopened')
            ORDER BY prior.sequence DESC LIMIT 1
        ) AS opening ON true
        WHERE (event.project_id, event.incident_id, event.sequence) = (p_project, msg.source_id, msg.sequence)
          AND event.disposition = msg.kind;
    ELSE
        RETURN '{"status":"unsupported_kind"}'::jsonb;
    END IF;
    IF NOT FOUND THEN
        RETURN '{"status":"source_unavailable"}'::jsonb;
    END IF;

    -- Project only the approved display fields. No labels, query text, or arbitrary payload values.
    SELECT jsonb_build_object(
        'status', 'prepared', 'recipient', destination->>'recipient', 'kind', msg.kind,
        'incident_id', msg.source_id, 'rule_id', source.rule_id, 'severity', source.severity,
        'project_name', CASE WHEN octet_length(project.name) <= 80
            AND project.name COLLATE "C" !~ '[[:cntrl:]]' THEN project.name ELSE '' END,
        'rule_name', CASE WHEN jsonb_typeof(spec.value->'name') = 'string'
            AND octet_length(spec.value->>'name') <= 120
            AND (spec.value->>'name') COLLATE "C" !~ '[[:cntrl:]]' THEN spec.value->>'name' ELSE '' END,
        'org_slug', org.slug, 'project_slug', project.slug,
        'started_at', to_char(source.started_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
        'occurred_at', to_char(source.occurred_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
        'value', CASE WHEN octet_length(source.value::text) <= 48
            AND source.value::text NOT IN ('NaN', 'Infinity', '-Infinity') THEN source.value::text ELSE '' END,
        'threshold', CASE WHEN msg.kind <> 'test' AND spec.value->>'type' = 'threshold'
            AND jsonb_typeof(bound.value) = 'number' AND octet_length(bound.value::text) <= 48
            THEN CASE WHEN msg.kind = 'resolved' THEN bound.value::text
                      ELSE coalesce(comparator.value || ' ' || bound.value::text, '') END ELSE '' END,
        'window', CASE WHEN jsonb_typeof(spec.value->'window') = 'string' AND octet_length(spec.value->>'window') <= 12
            AND (spec.value->>'window') COLLATE "C" ~ '^[1-9][0-9]*[smhdw]$'
            THEN spec.value->>'window' ELSE '' END
    ) INTO display
    FROM public.projects AS project
    JOIN public.organizations AS org ON org.id = project.org_id
    JOIN public.alert_rule_versions AS version ON (version.project_id, version.rule_id, version.version)
        = (project.id, source.rule_id, source.rule_version)
    CROSS JOIN LATERAL (SELECT version.spec AS value) AS spec
    CROSS JOIN LATERAL (SELECT spec.value->'condition' AS value) AS condition
    CROSS JOIN LATERAL (SELECT CASE WHEN msg.kind = 'resolved'
        THEN coalesce(condition.value->'resolve_value', condition.value->'value')
        ELSE condition.value->'value' END AS value) AS bound
    CROSS JOIN LATERAL (SELECT CASE condition.value->>'op'
        WHEN 'gt' THEN '>' WHEN 'gte' THEN '>=' WHEN 'lt' THEN '<' WHEN 'lte' THEN '<='
        END AS value) AS comparator
    WHERE project.id = p_project AND version.spec IS NOT NULL
      AND octet_length(org.slug) <= 256 AND octet_length(project.slug) <= 256;
    RETURN coalesce(display, '{"status":"source_unavailable"}'::jsonb);
END;
$$;

CREATE FUNCTION public.notification_alert_email_authorize(p_project bigint, p_key text, p_lease uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    permit jsonb := public.notification_outbox_authorize(p_project, p_key, p_lease);
    destination jsonb;
BEGIN
    IF permit->>'status' IS DISTINCT FROM 'authorized' THEN
        RETURN jsonb_build_object('status', permit->>'status');
    END IF;
    IF permit->>'transport' IS DISTINCT FROM 'email' THEN
        RETURN '{"status":"unsupported_transport"}'::jsonb;
    END IF;
    -- Refresh eligibility in this transaction immediately after the lease fence. The deletion
    -- epoch lock remains held until commit, and the raw authorization receipt stays in PostgreSQL.
    destination := public.notification_channel_lookup(p_project, permit->>'channel_id', 'email');
    IF destination->>'status' IS DISTINCT FROM 'active' THEN
        RETURN destination;
    END IF;
    RETURN jsonb_build_object('status', 'authorized', 'recipient', destination->>'recipient');
END;
$$;

REVOKE ALL ON FUNCTION public.notification_alert_email_prepare(bigint, text, uuid),
    public.notification_alert_email_authorize(bigint, text, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.notification_alert_email_prepare(bigint, text, uuid),
    public.notification_alert_email_authorize(bigint, text, uuid) TO bind_worker;
