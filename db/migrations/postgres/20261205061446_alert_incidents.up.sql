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
    flaps integer NOT NULL DEFAULT 0 CHECK (flaps >= 0),
    was_silenced boolean NOT NULL DEFAULT false,
    event_count bigint NOT NULL DEFAULT 0 CHECK (event_count >= 0),
    PRIMARY KEY (project_id, id),
    UNIQUE (project_id, id, rule_id),
    FOREIGN KEY (project_id, rule_id, rule_version)
        REFERENCES public.alert_rule_versions (project_id, rule_id, version) ON DELETE CASCADE,
    CHECK ((acknowledged_at IS NULL) = (acknowledged_by IS NULL))
);

-- NULL is the rule-wide fingerprint, not a second kind of open incident.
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
    labels jsonb NOT NULL CHECK (jsonb_typeof(labels) = 'object'),
    firing boolean NOT NULL,
    PRIMARY KEY (project_id, incident_id, instance_key),
    FOREIGN KEY (project_id, incident_id) REFERENCES public.incidents (project_id, id) ON DELETE CASCADE
);

CREATE TABLE public.incident_events (
    project_id bigint NOT NULL,
    incident_id uuid NOT NULL,
    sequence bigint NOT NULL CHECK (sequence > 0),
    kind text NOT NULL CHECK (kind IN ('firing', 'instance_firing', 'instance_resolved', 'resolved',
                                      'reopened', 'acknowledged', 'renotify')),
    occurred_at timestamptz NOT NULL,
    rule_id text COLLATE "C" NOT NULL,
    rule_version bigint,
    instance_key text COLLATE "C",
    labels jsonb CHECK (jsonb_typeof(labels) = 'object'),
    value numeric,
    actor_user_id uuid,
    -- Retain the recorded match even after the schedule itself is removed.
    window_id uuid,
    PRIMARY KEY (project_id, incident_id, sequence),
    FOREIGN KEY (project_id, incident_id, rule_id)
        REFERENCES public.incidents (project_id, id, rule_id) ON DELETE CASCADE,
    FOREIGN KEY (project_id, rule_id, rule_version)
        REFERENCES public.alert_rule_versions (project_id, rule_id, version)
        ON DELETE NO ACTION DEFERRABLE INITIALLY DEFERRED,
    CHECK (kind = 'acknowledged' OR rule_version IS NOT NULL)
);
CREATE INDEX incident_events_project_time ON public.incident_events (project_id, occurred_at);

CREATE TABLE public.alert_suppression_windows (
    project_id bigint NOT NULL REFERENCES public.projects (id) ON DELETE CASCADE,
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
    CHECK ((jsonb_typeof(matcher) = 'object' AND (
        (matcher - 'rule_ids' = '{}'::jsonb AND jsonb_typeof(matcher->'rule_ids') = 'array'
            AND matcher->'rule_ids' <> '[]'::jsonb)
        OR (matcher - 'labels' = '{}'::jsonb AND jsonb_typeof(matcher->'labels') = 'object'
            AND matcher->'labels' <> '{}'::jsonb
            AND (matcher->'labels') - ARRAY['env', 'service', 'event_type'] = '{}'::jsonb)
    )) IS TRUE),
    CHECK (((kind = 'silence' AND starts_at < ends_at AND isfinite(starts_at) AND isfinite(ends_at)
            AND reason IS NOT NULL AND btrim(reason) <> ''
            AND num_nonnulls(weekday, start_time, duration_minutes, time_zone) = 0)
        OR (kind = 'maintenance' AND weekday BETWEEN 1 AND 7 AND start_time < time '24:00'
            AND duration_minutes BETWEEN 1 AND 10080 AND time_zone IS NOT NULL AND btrim(time_zone) <> ''
            AND num_nonnulls(starts_at, ends_at, reason) = 0)) IS TRUE)
);

ALTER TABLE public.incidents ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.incidents FORCE ROW LEVEL SECURITY;
CREATE POLICY incidents_scope ON public.incidents
    USING (project_id = nullif(current_setting('bind.project_id', true), '')::bigint);

ALTER TABLE public.incident_instances ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.incident_instances FORCE ROW LEVEL SECURITY;
CREATE POLICY incident_instances_scope ON public.incident_instances
    USING (project_id = nullif(current_setting('bind.project_id', true), '')::bigint);

ALTER TABLE public.incident_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.incident_events FORCE ROW LEVEL SECURITY;
CREATE POLICY incident_events_scope ON public.incident_events
    USING (project_id = nullif(current_setting('bind.project_id', true), '')::bigint);

ALTER TABLE public.alert_suppression_windows ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.alert_suppression_windows FORCE ROW LEVEL SECURITY;
CREATE POLICY alert_suppression_windows_scope ON public.alert_suppression_windows
    USING (project_id = nullif(current_setting('bind.project_id', true), '')::bigint);

-- Storage only: no runtime access or evaluator/notification privileges.
REVOKE ALL ON public.incidents, public.incident_instances, public.incident_events,
    public.alert_suppression_windows FROM PUBLIC;
