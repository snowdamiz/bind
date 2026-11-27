-- The ledger retains the first qualified log even after record replay or deletion.
CREATE INDEX usage_ledger_project_segment_idx ON public.usage_ledger (project_id, segment_id);

CREATE TABLE public.alert_starter_provisions (
    project_id bigint PRIMARY KEY REFERENCES public.projects (id) ON DELETE CASCADE
);
REVOKE ALL ON public.alert_starter_provisions FROM PUBLIC;

ALTER TABLE public.alert_rule_versions
    ALTER COLUMN actor_user_id DROP NOT NULL,
    ADD CONSTRAINT alert_rule_version_actor CHECK (
        actor_user_id IS NOT NULL OR
        (version = 1 AND (spec #>> '{ownership,origin}') IS NOT DISTINCT FROM 'system')
    );

CREATE FUNCTION public.alert_provision_starters_on_first_finish() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    candidate record;
    claimed bigint[] := '{}';
    previous_org text := coalesce(current_setting('bind.org_id', true), '');
    previous_project text := coalesce(current_setting('bind.project_id', true), '');
    defaults constant jsonb := '{
        "spec_version": 1, "severity": "warning", "enabled": true,
        "every": "1m", "resolve_after": "5m", "delay": "60s", "no_data": "keep",
        "incident_per": "rule", "channels": [], "renotify": null,
        "ownership": {"origin": "system", "pinned": false, "user_modified": []}
    }';
BEGIN
    FOR candidate IN
        SELECT authority.project_id, authority.org_id
        FROM (
            SELECT DISTINCT ledger.project_id
            FROM public.loader_unit_segments AS member
            JOIN public.usage_ledger AS ledger ON ledger.segment_id = member.ordinal
            WHERE (member.shard_id, member.first_ordinal) = (NEW.shard_id, NEW.first_ordinal)
        ) AS charged
        JOIN public.deletion_project_epochs AS authority USING (project_id)
        WHERE NOT EXISTS (
            SELECT FROM public.usage_ledger AS prior
            JOIN public.loader_unit_segments AS member ON member.ordinal = prior.segment_id
            WHERE prior.project_id = charged.project_id
                AND (member.shard_id, member.first_ordinal) <> (NEW.shard_id, NEW.first_ordinal)
        )
        ORDER BY authority.project_id
    LOOP
        -- Project deletion takes this same state row exclusively. Keep the
        -- physical project alive through the claim and both version inserts.
        PERFORM FROM public.loader_raw_project_states
        WHERE project_id = candidate.project_id AND NOT deleted FOR SHARE;
        IF NOT FOUND THEN
            CONTINUE;
        END IF;
        PERFORM set_config('bind.org_id', candidate.org_id::text, true);
        PERFORM FROM public.projects WHERE id = candidate.project_id FOR KEY SHARE;
        IF NOT FOUND THEN
            CONTINUE;
        END IF;
        INSERT INTO public.alert_starter_provisions (project_id) VALUES (candidate.project_id)
        ON CONFLICT (project_id) DO NOTHING;
        IF FOUND THEN
            claimed := array_append(claimed, candidate.project_id);
        END IF;
    END LOOP;

    -- Claim in project order before taking the audit chain locks in org order.
    FOR candidate IN
        SELECT project_id, org_id FROM public.deletion_project_epochs
        WHERE project_id = ANY(claimed) ORDER BY org_id, project_id
    LOOP
        PERFORM set_config('bind.org_id', candidate.org_id::text, true);
        PERFORM set_config('bind.project_id', candidate.project_id::text, true);
        WITH starters AS (
            SELECT 'alr_' || replace(gen_random_uuid()::text, '-', '') AS id, definition
            FROM (VALUES
                ('{
                    "name": "Production ingestion stopped", "type": "ingestion_stopped",
                    "query": {"builtin": "log_count", "scope": {"env": "production"}, "group_by": ["env", "service"]},
                    "window": "15m", "for": "15m"
                }'::jsonb),
                ('{
                    "name": "Error rate spike", "type": "anomaly",
                    "query": {"builtin": "error_rate", "group_by": ["service"]},
                    "condition": {"measure": "error_rate"}, "k": 3, "direction": "up", "min_delta": 2,
                    "window": "5m", "for": "5m"
                }'::jsonb)
            ) AS template(definition)
        ), heads AS (
            INSERT INTO public.alert_rules (project_id, id, head_version)
            SELECT candidate.project_id, id, 1 FROM starters
        ), versions AS (
            INSERT INTO public.alert_rule_versions (project_id, rule_id, version, spec, validation)
            SELECT candidate.project_id, id, 1, defaults || definition || jsonb_build_object('id', id),
                '{"execution":"not_applicable","source":"rollup","basis":"system_starter"}'::jsonb
            FROM starters
            RETURNING rule_id
        )
        INSERT INTO public.audit_log (org_id, project_id, actor_type, action, target_type, target_id, metadata)
        SELECT candidate.org_id, candidate.project_id, 'system', 'alert_rule.create', 'alert_rule', rule_id,
            '{"version":"1"}'::jsonb
        FROM versions ORDER BY rule_id;
    END LOOP;
    PERFORM set_config('bind.project_id', previous_project, true);
    PERFORM set_config('bind.org_id', previous_org, true);
    RETURN NULL;
END;
$$;

REVOKE EXECUTE ON FUNCTION public.alert_provision_starters_on_first_finish() FROM PUBLIC;

CREATE TRIGGER alert_provision_starters_on_first_finish
    AFTER UPDATE OF first_finished_at ON public.loader_units FOR EACH ROW
    WHEN (OLD.first_finished_at IS NULL AND NEW.first_finished_at IS NOT NULL AND NEW.log_rows > 0)
    EXECUTE FUNCTION public.alert_provision_starters_on_first_finish();
