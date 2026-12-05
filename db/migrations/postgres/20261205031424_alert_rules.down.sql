DROP FUNCTION public.alert_append_rule_version(bigint, text, bigint, jsonb, jsonb, uuid);
ALTER TABLE public.alert_rules DROP CONSTRAINT alert_rules_head_version_fk;
DROP TABLE public.alert_rule_versions;
DROP TABLE public.alert_rules;
