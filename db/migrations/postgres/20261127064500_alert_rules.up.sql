CREATE TABLE public.alert_rules (
    project_id bigint NOT NULL REFERENCES public.projects (id) ON DELETE CASCADE,
    id text COLLATE "C" NOT NULL CHECK (id ~ '^alr_[A-Za-z0-9]{4,64}$'),
    head_version bigint NOT NULL CHECK (head_version > 0),
    PRIMARY KEY (project_id, id)
);

CREATE TABLE public.alert_rule_versions (
    project_id bigint NOT NULL,
    rule_id text COLLATE "C" NOT NULL,
    version bigint NOT NULL CHECK (version > 0),
    spec jsonb,
    validation jsonb,
    actor_user_id uuid NOT NULL,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (project_id, rule_id, version),
    FOREIGN KEY (project_id, rule_id)
        REFERENCES public.alert_rules (project_id, id) ON DELETE CASCADE,
    CHECK (
        (version > 1 AND spec IS NULL AND validation IS NULL)
        OR (
            jsonb_typeof(spec) = 'object' AND spec->>'id' = rule_id
            AND spec->'spec_version' = '1'::jsonb
            AND spec->>'type' IN ('threshold', 'change', 'anomaly', 'absence',
                'ingestion_stopped', 'quota', 'new_error_template', 'drift')
            AND jsonb_typeof(validation) = 'object'
            AND validation->>'execution' IN ('measured', 'not_applicable')
        ) IS TRUE
    )
);

ALTER TABLE public.alert_rules ADD CONSTRAINT alert_rules_head_version_fk
    FOREIGN KEY (project_id, id, head_version)
    REFERENCES public.alert_rule_versions (project_id, rule_id, version)
    DEFERRABLE INITIALLY DEFERRED;

ALTER TABLE public.alert_rules ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.alert_rules FORCE ROW LEVEL SECURITY;
CREATE POLICY alert_rules_scope ON public.alert_rules
    USING (project_id = (SELECT public.event_visibility_project()));

ALTER TABLE public.alert_rule_versions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.alert_rule_versions FORCE ROW LEVEL SECURITY;
CREATE POLICY alert_rule_versions_scope ON public.alert_rule_versions
    USING (project_id = (SELECT public.event_visibility_project()));

CREATE FUNCTION public.alert_publish_rule(
    p_project bigint, p_id text, p_expected bigint, p_spec jsonb, p_validation jsonb,
    p_user uuid, p_registry bigint, p_deletion bigint
) RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    current_head bigint;
    current_spec jsonb;
    next_version bigint;
    operation text;
    active_count integer;
    raw_count integer;
BEGIN
    IF p_project IS NULL OR p_project IS DISTINCT FROM public.event_visibility_project()
        OR p_user IS NULL OR p_user IS DISTINCT FROM nullif(current_setting('bind.user_id', true), '')::uuid
        OR NOT public.dashboard_user_can_edit(p_project, p_user) THEN
        RETURN 'alert_edit_denied';
    END IF;

    IF NOT public.dashboard_lock_save_basis(p_project, p_registry, p_deletion) THEN
        RETURN 'alert_authority_changed';
    END IF;

    -- A project's live-rule counts and head changes share this transaction lock.
    PERFORM pg_advisory_xact_lock(hashtextextended(p_project::text, 86233911));

    SELECT head_version INTO current_head FROM public.alert_rules
    WHERE (project_id, id) = (p_project, p_id)
    FOR UPDATE;

    IF current_head IS NULL AND (p_expected IS NOT NULL OR p_spec IS NULL) THEN
        RETURN 'alert_not_found';
    END IF;
    IF current_head IS DISTINCT FROM p_expected THEN
        RETURN 'alert_head_conflict';
    END IF;

    IF current_head IS NULL THEN
        next_version := 1;
        operation := 'create';
    ELSE
        SELECT spec INTO current_spec FROM public.alert_rule_versions
        WHERE (project_id, rule_id, version) = (p_project, p_id, current_head);
        IF current_spec IS NULL THEN
            RETURN 'alert_not_found';
        END IF;
        IF current_spec->>'type' = 'quota' AND (p_spec->>'type') IS DISTINCT FROM 'quota' THEN
            RETURN 'alert_quota_protected';
        END IF;
        next_version := current_head + 1;
        operation := CASE WHEN p_spec IS NULL THEN 'delete' ELSE 'update' END;
    END IF;

    IF p_spec IS NOT NULL THEN
        SELECT count(*), count(*) FILTER (WHERE version.validation->>'source' = 'ir')
        INTO active_count, raw_count
        FROM public.alert_rules AS rule
        JOIN public.alert_rule_versions AS version
            ON (version.project_id, version.rule_id, version.version) =
               (rule.project_id, rule.id, rule.head_version)
        WHERE rule.project_id = p_project AND rule.id <> p_id AND version.spec IS NOT NULL;

        IF active_count >= 100 OR (raw_count >= 20 AND p_validation->>'source' = 'ir') THEN
            RETURN 'alert_limit_reached';
        END IF;
    END IF;

    IF current_head IS NULL THEN
        INSERT INTO public.alert_rules (project_id, id, head_version) VALUES (p_project, p_id, next_version);
    ELSE
        UPDATE public.alert_rules SET head_version = next_version
        WHERE (project_id, id) = (p_project, p_id);
    END IF;

    INSERT INTO public.alert_rule_versions (project_id, rule_id, version, spec, validation, actor_user_id)
    VALUES (p_project, p_id, next_version, p_spec, p_validation, p_user);

    INSERT INTO public.audit_log (org_id, project_id, actor_type, actor_id, action, target_type, target_id, metadata)
    SELECT project.org_id, p_project, 'user', p_user::text, 'alert_rule.' || operation, 'alert_rule', p_id,
           jsonb_build_object('version', next_version::text)
    FROM public.projects AS project WHERE project.id = p_project;

    RETURN next_version::text;
END;
$$;

REVOKE ALL ON public.alert_rules, public.alert_rule_versions FROM PUBLIC;
REVOKE ALL ON FUNCTION public.alert_publish_rule(bigint, text, bigint, jsonb, jsonb, uuid, bigint, bigint)
    FROM PUBLIC;
GRANT SELECT ON public.alert_rules, public.alert_rule_versions TO bind_api, bind_worker;
GRANT EXECUTE ON FUNCTION public.alert_publish_rule(bigint, text, bigint, jsonb, jsonb, uuid, bigint, bigint)
    TO bind_api;
