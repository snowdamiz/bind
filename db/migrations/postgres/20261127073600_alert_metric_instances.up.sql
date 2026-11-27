CREATE SEQUENCE public.alert_metric_attempt_seq AS bigint;
REVOKE ALL ON SEQUENCE public.alert_metric_attempt_seq FROM PUBLIC;
GRANT USAGE ON SEQUENCE public.alert_metric_attempt_seq TO bind_worker;

CREATE TABLE public.alert_metric_instances (
    project_id bigint NOT NULL,
    rule_id text COLLATE "C" NOT NULL,
    rule_version bigint NOT NULL,
    instance_key text COLLATE "C" NOT NULL CHECK (octet_length(instance_key) <= 1024),
    last_attempt bigint NOT NULL CHECK (last_attempt > 0),
    evaluated_through bigint CHECK (evaluated_through >= 0 AND evaluated_through % 60000000000 = 0),
    snapshot jsonb NOT NULL CHECK (jsonb_typeof(snapshot) = 'object' AND octet_length(snapshot::text) <= 4096),
    PRIMARY KEY (project_id, rule_id, rule_version, instance_key),
    FOREIGN KEY (project_id, rule_id, rule_version)
        REFERENCES public.alert_rule_versions (project_id, rule_id, version) ON DELETE CASCADE
);

ALTER TABLE public.alert_metric_instances ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.alert_metric_instances FORCE ROW LEVEL SECURITY;
CREATE POLICY alert_metric_instance_scope ON public.alert_metric_instances
    USING (project_id = (SELECT public.event_visibility_project()));
REVOKE ALL ON public.alert_metric_instances FROM PUBLIC;
GRANT SELECT ON public.alert_metric_instances TO bind_worker;

CREATE FUNCTION public.alert_commit_metric_instance(
    p_project bigint, p_rule text, p_version bigint, p_epoch bigint, p_instance text,
    p_expected bigint, p_attempt bigint, p_horizon bigint, p_snapshot jsonb
) RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    old_attempt bigint;
    old_horizon bigint;
    locked_epoch bigint;
BEGIN
    IF p_project IS NULL OR p_project IS DISTINCT FROM public.event_visibility_project()
        OR p_rule IS NULL OR p_version IS NULL OR p_epoch IS NULL OR p_instance IS NULL
        OR p_attempt IS NULL OR p_attempt <= 0 OR p_attempt <= p_expected THEN
        RETURN 'superseded';
    END IF;

    locked_epoch := public.alert_incident_lock_epoch(p_project);
    IF locked_epoch IS DISTINCT FROM p_epoch OR NOT EXISTS (
        SELECT FROM public.deletion_read_snapshot(p_project) WHERE decision = 'exclude_records'
    ) THEN
        RETURN 'authority_changed';
    END IF;

    -- Use the same lock order as incident observations before taking the instance lock.
    PERFORM pg_advisory_xact_lock_shared(hashtextextended(p_project::text, 81450831));
    PERFORM 1
    FROM public.alert_rules AS rule
    JOIN public.alert_rule_versions AS version ON (version.project_id, version.rule_id, version.version)
        = (rule.project_id, rule.id, rule.head_version)
    WHERE (rule.project_id, rule.id, rule.head_version) = (p_project, p_rule, p_version)
      AND version.spec->'enabled' = 'true'::jsonb
      AND version.spec->>'type' IN ('threshold', 'change', 'anomaly', 'absence', 'ingestion_stopped', 'quota')
    FOR UPDATE OF rule;
    IF NOT FOUND THEN
        RETURN 'authority_changed';
    END IF;

    SELECT last_attempt, evaluated_through INTO old_attempt, old_horizon
    FROM public.alert_metric_instances
    WHERE (project_id, rule_id, rule_version, instance_key) = (p_project, p_rule, p_version, p_instance)
    FOR UPDATE;
    IF old_attempt IS DISTINCT FROM p_expected OR p_horizon <= old_horizon THEN
        RETURN 'superseded';
    END IF;

    INSERT INTO public.alert_metric_instances AS state
        (project_id, rule_id, rule_version, instance_key, last_attempt, evaluated_through, snapshot)
    VALUES (p_project, p_rule, p_version, p_instance, p_attempt, coalesce(p_horizon, old_horizon), p_snapshot)
    ON CONFLICT (project_id, rule_id, rule_version, instance_key) DO UPDATE
        SET last_attempt = EXCLUDED.last_attempt, evaluated_through = EXCLUDED.evaluated_through,
            snapshot = EXCLUDED.snapshot;
    RETURN 'committed';
END;
$$;

REVOKE ALL ON FUNCTION public.alert_commit_metric_instance(bigint, text, bigint, bigint, text,
    bigint, bigint, bigint, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.alert_commit_metric_instance(bigint, text, bigint, bigint, text,
    bigint, bigint, bigint, jsonb) TO bind_worker;
