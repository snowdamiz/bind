-- Refuse rollback once starter history exists rather than delete its versions.
ALTER TABLE public.alert_rule_versions ALTER COLUMN actor_user_id SET NOT NULL;
ALTER TABLE public.alert_rule_versions DROP CONSTRAINT alert_rule_version_actor;

DROP TRIGGER alert_provision_starters_on_first_finish ON public.loader_units;
DROP FUNCTION public.alert_provision_starters_on_first_finish();
DROP TABLE public.alert_starter_provisions;
DROP INDEX public.usage_ledger_project_segment_idx;
