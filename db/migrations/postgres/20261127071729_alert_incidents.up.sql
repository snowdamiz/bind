CREATE TABLE public.incidents (
    project_id bigint NOT NULL,
    id uuid NOT NULL DEFAULT gen_random_uuid(),
    rule_id text COLLATE "C" NOT NULL,
    rule_version bigint NOT NULL,
    fingerprint_instance text COLLATE "C",
    severity text NOT NULL CHECK (severity IN ('info', 'warning', 'critical')),
    opening_value numeric,
    peak_value numeric,
    opened_at timestamptz NOT NULL,
    firing_since timestamptz NOT NULL,
    resolved_at timestamptz,
    acknowledged_at timestamptz,
    acknowledged_by uuid,
    flaps integer NOT NULL DEFAULT 0,
    was_silenced boolean NOT NULL DEFAULT false,
    last_firing_notice_at timestamptz,
    last_notice_at timestamptz,
    event_count bigint NOT NULL DEFAULT 0,
    PRIMARY KEY (project_id, id),
    FOREIGN KEY (project_id, rule_id, rule_version)
        REFERENCES public.alert_rule_versions (project_id, rule_id, version) ON DELETE CASCADE,
    CHECK ((acknowledged_at IS NULL) = (acknowledged_by IS NULL))
);

CREATE UNIQUE INDEX incidents_open_fingerprint
    ON public.incidents (project_id, rule_id, fingerprint_instance) NULLS NOT DISTINCT
    WHERE resolved_at IS NULL;
CREATE INDEX incidents_fingerprint_history
    ON public.incidents (project_id, rule_id, fingerprint_instance, resolved_at DESC);
CREATE INDEX incidents_project_history ON public.incidents (project_id, opened_at DESC, id DESC);
CREATE INDEX incidents_project_resolved ON public.incidents (project_id, resolved_at)
    WHERE resolved_at IS NOT NULL;

CREATE TABLE public.incident_instances (
    project_id bigint NOT NULL,
    incident_id uuid NOT NULL,
    instance_key text COLLATE "C" NOT NULL,
    labels jsonb NOT NULL,
    firing boolean NOT NULL,
    PRIMARY KEY (project_id, incident_id, instance_key),
    FOREIGN KEY (project_id, incident_id) REFERENCES public.incidents ON DELETE CASCADE
);

CREATE TABLE public.incident_events (
    project_id bigint NOT NULL,
    incident_id uuid NOT NULL,
    sequence bigint NOT NULL CHECK (sequence > 0),
    kind text NOT NULL CHECK (kind IN ('firing', 'instance_firing', 'instance_resolved', 'resolved',
                                      'reopened', 'acknowledged', 'renotify')),
    occurred_at timestamptz NOT NULL,
    rule_version bigint,
    instance_key text COLLATE "C",
    labels jsonb,
    value numeric,
    actor_user_id uuid,
    window_id uuid,
    disposition text NOT NULL CHECK (disposition IN ('none', 'firing', 'resolved', 'renotify',
                                                      'silenced', 'grouped', 'acknowledged', 'not_due')),
    PRIMARY KEY (project_id, incident_id, sequence),
    FOREIGN KEY (project_id, incident_id) REFERENCES public.incidents ON DELETE CASCADE
);

CREATE INDEX incident_events_project_time ON public.incident_events (project_id, occurred_at);

CREATE TABLE public.alert_incident_observations (
    project_id bigint NOT NULL,
    rule_id text COLLATE "C" NOT NULL,
    rule_version bigint NOT NULL,
    instance_key text COLLATE "C" NOT NULL,
    observed_at timestamptz NOT NULL,
    fingerprint_instance text COLLATE "C",
    kind text NOT NULL,
    value numeric,
    labels jsonb NOT NULL,
    incident_id uuid,
    event_sequence bigint,
    PRIMARY KEY (project_id, rule_id, rule_version, instance_key, observed_at),
    FOREIGN KEY (project_id, rule_id, rule_version) REFERENCES public.alert_rule_versions ON DELETE CASCADE,
    FOREIGN KEY (project_id, incident_id, event_sequence) REFERENCES public.incident_events ON DELETE CASCADE,
    CHECK ((incident_id IS NULL) = (event_sequence IS NULL))
);
CREATE INDEX alert_incident_fingerprint_horizon ON public.alert_incident_observations
    (project_id, rule_id, fingerprint_instance, observed_at DESC);
CREATE INDEX alert_incident_observations_event ON public.alert_incident_observations
    (project_id, incident_id, event_sequence) WHERE incident_id IS NOT NULL;
CREATE INDEX alert_incident_observations_project_time ON public.alert_incident_observations (project_id, observed_at);

CREATE TABLE public.alert_suppression_windows (
    project_id bigint NOT NULL REFERENCES public.projects ON DELETE CASCADE,
    id uuid NOT NULL DEFAULT gen_random_uuid(),
    kind text NOT NULL CHECK (kind IN ('silence', 'maintenance')),
    matcher jsonb NOT NULL,
    reason text,
    starts_at timestamptz,
    ends_at timestamptz,
    weekday integer,
    start_time time,
    duration_minutes integer,
    time_zone text,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    created_by uuid NOT NULL,
    PRIMARY KEY (project_id, id),
    CHECK (((kind = 'silence' AND starts_at < ends_at AND reason IS NOT NULL
            AND num_nonnulls(weekday, start_time, duration_minutes, time_zone) = 0)
        OR (kind = 'maintenance' AND weekday BETWEEN 1 AND 7 AND start_time < time '24:00'
            AND duration_minutes BETWEEN 1 AND 10080 AND time_zone IS NOT NULL
            AND num_nonnulls(starts_at, ends_at) = 0)) IS TRUE)
);

DO $$
DECLARE
    relation text;
BEGIN
    FOREACH relation IN ARRAY ARRAY['incidents', 'incident_instances', 'incident_events',
                                     'alert_incident_observations', 'alert_suppression_windows'] LOOP
        EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', relation);
        EXECUTE format('ALTER TABLE public.%I FORCE ROW LEVEL SECURITY', relation);
        EXECUTE format('CREATE POLICY project_scope ON public.%I
            USING (project_id = (SELECT public.event_visibility_project()))', relation);
        EXECUTE format('REVOKE ALL ON public.%I FROM PUBLIC', relation);
    END LOOP;
END;
$$;

CREATE FUNCTION public.alert_incident_labels_valid(p_labels jsonb) RETURNS boolean
LANGUAGE sql IMMUTABLE STRICT SET search_path = pg_catalog
AS $$
    SELECT CASE WHEN jsonb_typeof(p_labels) <> 'object' THEN false ELSE NOT EXISTS (
        SELECT FROM jsonb_each(p_labels) AS label(key, value)
        WHERE key NOT IN ('env', 'service', 'event_type') OR jsonb_typeof(value) <> 'string'
           OR octet_length(value #>> '{}') NOT BETWEEN 1 AND 512
    ) END
$$;

CREATE FUNCTION public.alert_maintenance_active(
    p_at timestamptz, p_weekday integer, p_start time, p_minutes integer, p_zone text
) RETURNS boolean LANGUAGE sql STABLE STRICT SET search_path = pg_catalog
AS $$
    WITH local_day AS (
        SELECT (p_at AT TIME ZONE p_zone)::date AS today
    ), weekly_anchor AS (
        SELECT today - ((extract(isodow FROM today)::integer - p_weekday + 7) % 7) AS day
        FROM local_day
    ), starts AS (
        SELECT (day - days_ago + p_start) AT TIME ZONE p_zone AS instant
        FROM weekly_anchor CROSS JOIN (VALUES (0), (7)) AS week(days_ago)
    )
    SELECT EXISTS (SELECT FROM starts WHERE p_at >= instant AND p_at < instant + make_interval(mins => p_minutes))
$$;

CREATE FUNCTION public.alert_incident_lock_epoch(p_project bigint) RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    current_epoch bigint;
BEGIN
    IF p_project IS NULL OR p_project IS DISTINCT FROM public.event_visibility_project() THEN
        RETURN NULL;
    END IF;
    SELECT epoch INTO current_epoch FROM public.deletion_project_epochs WHERE project_id = p_project FOR SHARE;
    RETURN current_epoch;
END;
$$;

CREATE FUNCTION public.alert_incident_retention_cutoff() RETURNS timestamptz
LANGUAGE sql STABLE SET search_path = pg_catalog
AS $$
    SELECT ((transaction_timestamp() AT TIME ZONE 'UTC') - interval '13 months') AT TIME ZONE 'UTC'
$$;

CREATE FUNCTION public.alert_observe_incident(
    p_project bigint, p_rule text, p_version bigint, p_deletion_epoch bigint,
    p_instance text, p_at timestamptz, p_kind text, p_value numeric, p_labels jsonb
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    current_epoch bigint;
    rule_spec jsonb;
    fingerprint text;
    incident public.incidents%ROWTYPE;
    receipt public.alert_incident_observations%ROWTYPE;
    instance_firing boolean;
    event_kind text;
    event_sequence bigint;
    disposition text := 'none';
    window_id uuid;
    decision_at timestamptz;
    repeat_interval interval;
BEGIN
    IF p_project IS NULL OR p_project IS DISTINCT FROM public.event_visibility_project() THEN
        RETURN jsonb_build_object('status', 'scope_denied');
    END IF;
    IF p_rule IS NULL OR p_version IS NULL OR p_deletion_epoch IS NULL OR p_instance IS NULL
        OR octet_length(p_instance) > 1024 OR p_at IS NULL OR NOT isfinite(p_at) OR p_at < timestamptz '0001-01-01 00:00Z'
        OR p_at >= timestamptz '10000-01-01 00:00Z'
        OR p_kind IS NULL OR p_kind NOT IN ('firing', 'resolved', 'renotify', 'sample')
        OR p_value::text IN ('NaN', 'Infinity', '-Infinity')
        OR public.alert_incident_labels_valid(p_labels) IS DISTINCT FROM true
        OR (p_kind = 'sample' AND p_value IS NULL) THEN
        RETURN jsonb_build_object('status', 'invalid_observation');
    END IF;

    current_epoch := public.alert_incident_lock_epoch(p_project);
    IF current_epoch IS NULL OR current_epoch IS DISTINCT FROM p_deletion_epoch OR NOT EXISTS (
        SELECT FROM public.deletion_read_snapshot(p_project) WHERE decision = 'exclude_records'
    ) THEN
        RETURN jsonb_build_object('status', 'project_authority_changed');
    END IF;

    -- The project lock orders window changes with observations. The head row
    -- orders observations for one rule with each other and with T8.1 edits.
    PERFORM pg_advisory_xact_lock_shared(hashtextextended(p_project::text, 81450831));
    SELECT version.spec INTO rule_spec
    FROM public.alert_rules AS rule
    JOIN public.alert_rule_versions AS version ON (version.project_id, version.rule_id, version.version)
        = (rule.project_id, rule.id, rule.head_version)
    WHERE (rule.project_id, rule.id, rule.head_version) = (p_project, p_rule, p_version)
    FOR UPDATE OF rule;
    IF rule_spec IS NULL OR rule_spec->'enabled' IS DISTINCT FROM 'true'::jsonb THEN
        RETURN jsonb_build_object('status', 'rule_authority_changed');
    END IF;
    IF p_at < public.alert_incident_retention_cutoff() THEN
        RETURN jsonb_build_object('status', 'stale_observation');
    END IF;

    SELECT * INTO receipt FROM public.alert_incident_observations
    WHERE (project_id, rule_id, rule_version, instance_key, observed_at)
        = (p_project, p_rule, p_version, p_instance, p_at);
    IF FOUND AND p_kind <> 'sample' THEN
        IF (receipt.kind, receipt.value, receipt.labels) IS DISTINCT FROM (p_kind, p_value, p_labels) THEN
            RETURN jsonb_build_object('status', 'observation_conflict');
        END IF;
        RETURN jsonb_build_object('status', 'duplicate', 'incident_id', receipt.incident_id,
            'event_sequence', receipt.event_sequence::text, 'disposition', 'none');
    END IF;

    fingerprint := CASE rule_spec->>'incident_per' WHEN 'instance' THEN p_instance END;
    IF EXISTS (
        SELECT FROM public.alert_incident_observations
        WHERE (project_id, rule_id) = (p_project, p_rule)
          AND fingerprint_instance IS NOT DISTINCT FROM fingerprint AND observed_at > p_at
    ) THEN
        RETURN jsonb_build_object('status', 'stale_observation');
    END IF;

    SELECT * INTO incident FROM public.incidents
    WHERE (project_id, rule_id) = (p_project, p_rule)
      AND fingerprint_instance IS NOT DISTINCT FROM fingerprint AND resolved_at IS NULL
    FOR UPDATE;
    IF incident.id IS NOT NULL THEN
        SELECT firing INTO instance_firing FROM public.incident_instances
        WHERE (project_id, incident_id, instance_key) = (p_project, incident.id, p_instance);
    END IF;

    IF p_kind = 'firing' THEN
        IF incident.id IS NULL THEN
            SELECT * INTO incident FROM public.incidents
            WHERE (project_id, rule_id) = (p_project, p_rule)
              AND fingerprint_instance IS NOT DISTINCT FROM fingerprint
              AND resolved_at BETWEEN p_at - interval '30 minutes' AND p_at
            ORDER BY resolved_at DESC, opened_at DESC, id DESC LIMIT 1 FOR UPDATE;
            IF incident.id IS NULL THEN
                INSERT INTO public.incidents
                    (project_id, rule_id, rule_version, fingerprint_instance, severity, opened_at,
                     firing_since, opening_value, peak_value)
                VALUES (p_project, p_rule, p_version, fingerprint, rule_spec->>'severity',
                        p_at, p_at, p_value, p_value)
                RETURNING * INTO incident;
                event_kind := 'firing';
            ELSE
                UPDATE public.incidents SET resolved_at = NULL, firing_since = p_at,
                    flaps = flaps + 1, acknowledged_at = NULL, acknowledged_by = NULL,
                    last_notice_at = NULL, last_firing_notice_at = NULL
                WHERE (project_id, id) = (p_project, incident.id) RETURNING * INTO incident;
                event_kind := 'reopened';
            END IF;
        ELSIF instance_firing IS DISTINCT FROM true THEN
            event_kind := 'instance_firing';
        END IF;
        IF event_kind IS NOT NULL THEN
            INSERT INTO public.incident_instances (project_id, incident_id, instance_key, labels, firing)
            VALUES (p_project, incident.id, p_instance, p_labels, true)
            ON CONFLICT (project_id, incident_id, instance_key)
            DO UPDATE SET firing = true, labels = EXCLUDED.labels;
            disposition := CASE
                WHEN incident.last_firing_notice_at > p_at - interval '10 minutes' THEN 'grouped'
                ELSE 'firing' END;
        END IF;
    ELSIF instance_firing THEN
        CASE p_kind
            WHEN 'resolved' THEN
                UPDATE public.incident_instances SET firing = false, labels = p_labels
                WHERE (project_id, incident_id, instance_key) = (p_project, incident.id, p_instance);
                IF EXISTS (SELECT FROM public.incident_instances
                    WHERE (project_id, incident_id) = (p_project, incident.id) AND firing) THEN
                    event_kind := 'instance_resolved';
                ELSE
                    event_kind := 'resolved';
                    disposition := 'resolved';
                END IF;
            WHEN 'renotify' THEN
                event_kind := 'renotify';
                -- T8.1 stores a positive integer followed by s, m, h, d, or w.
                repeat_interval := CASE right(rule_spec->>'renotify', 1)
                    WHEN 's' THEN interval '1 second' WHEN 'm' THEN interval '1 minute'
                    WHEN 'h' THEN interval '1 hour' WHEN 'd' THEN interval '24 hours'
                    WHEN 'w' THEN interval '168 hours' END
                    * trim(trailing 'smhdw' FROM rule_spec->>'renotify')::double precision;
                disposition := CASE
                    WHEN incident.acknowledged_at IS NOT NULL THEN 'acknowledged'
                    WHEN repeat_interval IS NULL
                      OR p_at < coalesce(incident.last_notice_at, incident.firing_since) + repeat_interval THEN 'not_due'
                    ELSE 'renotify' END;
            WHEN 'sample' THEN
                UPDATE public.incidents SET peak_value = p_value
                WHERE (project_id, id) = (p_project, incident.id)
                  AND (peak_value IS NULL OR peak_value < p_value);
        END CASE;
    END IF;

    IF event_kind IS NOT NULL THEN
        decision_at := clock_timestamp();
        SELECT id INTO window_id FROM public.alert_suppression_windows AS w
        WHERE w.project_id = p_project
          AND ((w.matcher->'rule_ids') ? p_rule OR p_labels @> (w.matcher->'labels'))
          AND CASE w.kind
            WHEN 'silence' THEN decision_at >= w.starts_at AND decision_at < w.ends_at
            ELSE public.alert_maintenance_active(decision_at, w.weekday, w.start_time,
                w.duration_minutes, w.time_zone) END
        ORDER BY w.created_at, w.id LIMIT 1;
        IF window_id IS NOT NULL AND disposition IN ('firing', 'resolved', 'renotify') THEN
            disposition := 'silenced';
        END IF;

        UPDATE public.incidents SET
            event_count = event_count + 1,
            was_silenced = was_silenced OR window_id IS NOT NULL,
            peak_value = greatest(peak_value, p_value),
            resolved_at = CASE WHEN event_kind = 'resolved' THEN p_at END,
            last_firing_notice_at = CASE WHEN disposition = 'firing' THEN p_at ELSE last_firing_notice_at END,
            last_notice_at = CASE WHEN disposition IN ('firing', 'renotify') THEN p_at ELSE last_notice_at END
        WHERE (project_id, id) = (p_project, incident.id) RETURNING event_count INTO event_sequence;
        INSERT INTO public.incident_events (project_id, incident_id, sequence, kind, occurred_at,
            rule_version, instance_key, labels, value, window_id, disposition)
        VALUES (p_project, incident.id, event_sequence, event_kind, p_at,
            p_version, p_instance, p_labels, p_value, window_id, disposition);
    END IF;

    -- Peak samples converge through MAX and carry no transition or delivery.
    IF p_kind <> 'sample' THEN
        INSERT INTO public.alert_incident_observations (project_id, rule_id, rule_version, instance_key,
            observed_at, fingerprint_instance, kind, value, labels, incident_id, event_sequence)
        VALUES (p_project, p_rule, p_version, p_instance, p_at, fingerprint, p_kind, p_value, p_labels,
            CASE WHEN event_sequence IS NOT NULL THEN incident.id END, event_sequence);
    END IF;
    RETURN jsonb_build_object('status', CASE WHEN event_kind IS NULL THEN 'no_event' ELSE 'applied' END,
        'incident_id', CASE WHEN event_sequence IS NOT NULL THEN incident.id END,
        'event_sequence', event_sequence::text, 'disposition', disposition);
END;
$$;

CREATE FUNCTION public.alert_incident_can_edit(p_project bigint, p_user uuid) RETURNS boolean
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog
AS $$
    SELECT p_user IS NOT NULL AND p_user = nullif(current_setting('bind.user_id', true), '')::uuid
        AND public.dashboard_user_can_edit(p_project, p_user)
$$;

CREATE FUNCTION public.alert_acknowledge_incident(p_project bigint, p_id uuid, p_user uuid, p_flaps integer)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    incident public.incidents%ROWTYPE;
BEGIN
    IF public.alert_incident_can_edit(p_project, p_user) IS DISTINCT FROM true THEN
        RETURN jsonb_build_object('status', 'alert_edit_denied');
    END IF;
    IF public.alert_incident_lock_epoch(p_project) IS NULL OR EXISTS (
        SELECT FROM public.deletion_read_snapshot(p_project) WHERE decision = 'project_deleted'
    ) THEN
        RETURN jsonb_build_object('status', 'project_not_found');
    END IF;

    SELECT * INTO incident FROM public.incidents WHERE (project_id, id) = (p_project, p_id) FOR UPDATE;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('status', 'incident_not_found');
    END IF;
    IF incident.flaps IS DISTINCT FROM p_flaps THEN
        RETURN jsonb_build_object('status', 'incident_changed');
    END IF;
    IF incident.acknowledged_at IS NULL THEN
        IF incident.resolved_at IS NOT NULL THEN
            RETURN jsonb_build_object('status', 'incident_resolved');
        END IF;
        UPDATE public.incidents SET acknowledged_at = clock_timestamp(), acknowledged_by = p_user,
            event_count = event_count + 1
        WHERE (project_id, id) = (p_project, p_id) RETURNING * INTO incident;
        INSERT INTO public.incident_events (project_id, incident_id, sequence, kind, occurred_at,
            actor_user_id, disposition)
        VALUES (p_project, p_id, incident.event_count, 'acknowledged', incident.acknowledged_at,
            p_user, 'none');
    END IF;
    RETURN jsonb_build_object('status', 'ok', 'id', p_id, 'acknowledged_at', incident.acknowledged_at,
        'acknowledged_by', incident.acknowledged_by, 'flaps', incident.flaps);
END;
$$;

CREATE FUNCTION public.alert_write_suppression_window(
    p_project bigint, p_user uuid, p_kind text, p_id uuid, p_document jsonb
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    matcher jsonb := p_document->'matcher';
    keys text[];
    rule_ids jsonb := matcher->'rule_ids';
    reason text := p_document->>'reason';
    starts text := p_document->>'starts_at';
    ends text := p_document->>'ends_at';
    weekday text := p_document->>'weekday';
    start_time text := p_document->>'start_time';
    minutes text := p_document->>'duration_minutes';
    zone text := p_document->>'time_zone';
    zoned_stamp constant text :=
        '^[0-9]{4}-[0-9]{2}-[0-9]{2}T([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](\.[0-9]{1,6})?(Z|[+-]([01][0-9]|2[0-3]):[0-5][0-9])$';
    saved public.alert_suppression_windows%ROWTYPE;
BEGIN
    IF public.alert_incident_can_edit(p_project, p_user) IS DISTINCT FROM true THEN
        RETURN jsonb_build_object('status', 'alert_edit_denied');
    END IF;
    IF public.alert_incident_lock_epoch(p_project) IS NULL OR EXISTS (
        SELECT FROM public.deletion_read_snapshot(p_project) WHERE decision = 'project_deleted'
    ) THEN
        RETURN jsonb_build_object('status', 'project_not_found');
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended(p_project::text, 81450831));
    IF p_kind IS NULL OR p_kind NOT IN ('silence', 'maintenance') THEN
        RETURN jsonb_build_object('status', 'invalid_suppression_window');
    END IF;
    IF p_document IS NULL THEN
        DELETE FROM public.alert_suppression_windows
        WHERE (project_id, id, kind) = (p_project, p_id, p_kind);
        RETURN jsonb_build_object('status', CASE WHEN FOUND THEN 'ok' ELSE 'window_not_found' END, 'id', p_id);
    END IF;

    IF jsonb_typeof(p_document) <> 'object' OR jsonb_typeof(matcher) IS DISTINCT FROM 'object'
        OR p_id IS NOT NULL THEN
        RETURN jsonb_build_object('status', 'invalid_suppression_window');
    END IF;
    SELECT array_agg(key) INTO keys FROM jsonb_object_keys(matcher) AS key;
    IF keys = ARRAY['rule_ids'] AND jsonb_typeof(rule_ids) = 'array' THEN
        IF jsonb_array_length(rule_ids) NOT BETWEEN 1 AND 100 OR EXISTS (
            SELECT FROM jsonb_array_elements(rule_ids) AS rule_id(value)
            WHERE jsonb_typeof(value) <> 'string' OR NOT EXISTS (
                SELECT FROM public.alert_rules AS rule
                JOIN public.alert_rule_versions AS version ON (version.project_id, version.rule_id, version.version)
                    = (rule.project_id, rule.id, rule.head_version)
                WHERE (rule.project_id, rule.id) = (p_project, value #>> '{}') AND version.spec IS NOT NULL
            )
        ) OR jsonb_array_length(rule_ids) <> (SELECT count(DISTINCT value) FROM jsonb_array_elements(rule_ids)) THEN
            RETURN jsonb_build_object('status', 'invalid_suppression_window');
        END IF;
    ELSIF keys IS DISTINCT FROM ARRAY['labels'] OR matcher->'labels' = '{}'::jsonb
        OR public.alert_incident_labels_valid(matcher->'labels') IS DISTINCT FROM true THEN
        RETURN jsonb_build_object('status', 'invalid_suppression_window');
    END IF;

    IF p_kind = 'silence' THEN
        IF (p_document - ARRAY['matcher', 'reason', 'starts_at', 'ends_at']) <> '{}'::jsonb
            OR jsonb_typeof(p_document->'reason') IS DISTINCT FROM 'string'
            OR btrim(reason) = '' OR octet_length(reason) > 1024
            OR (starts ~ zoned_stamp AND ends ~ zoned_stamp) IS DISTINCT FROM true
            OR NOT pg_input_is_valid(starts, 'timestamp with time zone')
            OR NOT pg_input_is_valid(ends, 'timestamp with time zone') THEN
            RETURN jsonb_build_object('status', 'invalid_suppression_window');
        END IF;
        IF starts::timestamptz >= ends::timestamptz THEN
            RETURN jsonb_build_object('status', 'invalid_suppression_window');
        END IF;
        INSERT INTO public.alert_suppression_windows
            (project_id, kind, matcher, reason, starts_at, ends_at, created_by)
        VALUES (p_project, p_kind, matcher, reason, starts::timestamptz, ends::timestamptz, p_user)
        RETURNING * INTO saved;
    ELSE
        IF (p_document - ARRAY['matcher', 'weekday', 'start_time', 'duration_minutes', 'time_zone']) <> '{}'::jsonb
            OR jsonb_typeof(p_document->'weekday') IS DISTINCT FROM 'number'
            OR jsonb_typeof(p_document->'duration_minutes') IS DISTINCT FROM 'number'
            OR (weekday ~ '^[1-7]$' AND minutes ~ '^[1-9][0-9]{0,4}$'
                AND start_time ~ '^([01][0-9]|2[0-3]):[0-5][0-9]$') IS DISTINCT FROM true
            OR NOT EXISTS (SELECT FROM pg_timezone_names WHERE name = zone AND (name = 'UTC' OR name LIKE '%/%')) THEN
            RETURN jsonb_build_object('status', 'invalid_suppression_window');
        END IF;
        IF minutes::integer > 10080 THEN
            RETURN jsonb_build_object('status', 'invalid_suppression_window');
        END IF;
        INSERT INTO public.alert_suppression_windows
            (project_id, kind, matcher, weekday, start_time, duration_minutes, time_zone, created_by)
        VALUES (p_project, p_kind, matcher, weekday::integer, start_time::time, minutes::integer, zone, p_user)
        RETURNING * INTO saved;
    END IF;
    RETURN jsonb_build_object('status', 'ok', 'window', to_jsonb(saved) - 'project_id');
END;
$$;

CREATE FUNCTION public.alert_prune_incident_history(p_project bigint) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    cutoff timestamptz := public.alert_incident_retention_cutoff();
BEGIN
    IF public.alert_incident_lock_epoch(p_project) IS NULL THEN
        RETURN false;
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended(p_project::text, 81450831));
    DELETE FROM public.incidents WHERE project_id = p_project AND resolved_at < cutoff;
    DELETE FROM public.incident_events WHERE project_id = p_project AND occurred_at < cutoff;
    DELETE FROM public.alert_incident_observations WHERE project_id = p_project AND observed_at < cutoff;
    RETURN true;
END;
$$;

REVOKE ALL ON FUNCTION public.alert_incident_labels_valid(jsonb),
    public.alert_maintenance_active(timestamptz, integer, time, integer, text),
    public.alert_incident_lock_epoch(bigint),
    public.alert_incident_retention_cutoff(),
    public.alert_incident_can_edit(bigint, uuid),
    public.alert_observe_incident(bigint, text, bigint, bigint, text, timestamptz, text, numeric, jsonb),
    public.alert_acknowledge_incident(bigint, uuid, uuid, integer),
    public.alert_write_suppression_window(bigint, uuid, text, uuid, jsonb),
    public.alert_prune_incident_history(bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.alert_observe_incident(bigint, text, bigint, bigint, text, timestamptz, text, numeric, jsonb),
    public.alert_prune_incident_history(bigint)
    TO bind_worker;
GRANT EXECUTE ON FUNCTION public.alert_acknowledge_incident(bigint, uuid, uuid, integer),
    public.alert_write_suppression_window(bigint, uuid, text, uuid, jsonb) TO bind_api;
GRANT SELECT ON public.incidents, public.incident_instances, public.incident_events,
    public.alert_suppression_windows TO bind_api;
GRANT SELECT ON public.incidents, public.incident_instances, public.incident_events TO bind_worker;
