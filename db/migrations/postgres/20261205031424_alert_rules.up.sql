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
    spec jsonb NOT NULL,
    validation jsonb NOT NULL,
    actor_user_id uuid,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (project_id, rule_id, version),
    FOREIGN KEY (project_id, rule_id)
        REFERENCES public.alert_rules (project_id, id) ON DELETE CASCADE,
    CHECK ((
        jsonb_typeof(spec) = 'object' AND spec->>'id' = rule_id
        AND spec->'spec_version' = '1'::jsonb
        AND spec->>'type' IN ('threshold', 'change', 'anomaly', 'absence',
            'ingestion_stopped', 'quota', 'new_error_template', 'drift')
        AND jsonb_typeof(validation) = 'object'
        AND validation->>'execution' IN ('measured', 'not_applicable')
    ) IS TRUE)
);

ALTER TABLE public.alert_rules ADD CONSTRAINT alert_rules_head_version_fk
    FOREIGN KEY (project_id, id, head_version)
    REFERENCES public.alert_rule_versions (project_id, rule_id, version)
    DEFERRABLE INITIALLY DEFERRED;

ALTER TABLE public.alert_rules ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.alert_rules FORCE ROW LEVEL SECURITY;
CREATE POLICY alert_rules_scope ON public.alert_rules
    USING (project_id = nullif(current_setting('bind.project_id', true), '')::bigint);

ALTER TABLE public.alert_rule_versions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.alert_rule_versions FORCE ROW LEVEL SECURITY;
CREATE POLICY alert_rule_versions_scope ON public.alert_rule_versions
    USING (project_id = nullif(current_setting('bind.project_id', true), '')::bigint);

-- Storage-only append; the caller must already have project scope. The schema
-- does not confer save authority or attest that validation actually ran.
-- Provenance remains in spec; actor_user_id is present when there is a user.
CREATE FUNCTION public.alert_append_rule_version(
    p_project bigint, p_id text, p_expected bigint, p_spec jsonb,
    p_validation jsonb, p_user uuid
) RETURNS text
LANGUAGE plpgsql SECURITY INVOKER SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    current_head bigint;
    next_version bigint;
BEGIN
    IF p_project IS NULL OR p_project IS DISTINCT FROM
        nullif(current_setting('bind.project_id', true), '')::bigint THEN
        RAISE EXCEPTION 'alert append requires matching project scope'
            USING ERRCODE = '42501';
    END IF;

    IF p_expected IS NULL THEN
        INSERT INTO public.alert_rules (project_id, id, head_version)
        VALUES (p_project, p_id, 1)
        ON CONFLICT (project_id, id) DO NOTHING;
        IF NOT FOUND THEN
            RETURN 'alert_head_conflict';
        END IF;
        next_version := 1;
    ELSE
        SELECT head_version INTO current_head FROM public.alert_rules
        WHERE (project_id, id) = (p_project, p_id) FOR NO KEY UPDATE;

        IF NOT FOUND THEN
            RETURN 'alert_not_found';
        END IF;
        IF current_head IS DISTINCT FROM p_expected THEN
            RETURN 'alert_head_conflict';
        END IF;
        next_version := current_head + 1;
    END IF;

    INSERT INTO public.alert_rule_versions (project_id, rule_id, version, spec, validation, actor_user_id)
    VALUES (p_project, p_id, next_version, p_spec, p_validation, p_user);

    IF p_expected IS NOT NULL THEN
        UPDATE public.alert_rules SET head_version = next_version
        WHERE (project_id, id) = (p_project, p_id);
    END IF;
    RETURN next_version::text;
END;
$$;

-- No runtime grants until the authorized save path is qualified.
REVOKE ALL ON public.alert_rules, public.alert_rule_versions FROM PUBLIC;
REVOKE ALL ON FUNCTION public.alert_append_rule_version(bigint, text, bigint, jsonb, jsonb, uuid)
    FROM PUBLIC;
