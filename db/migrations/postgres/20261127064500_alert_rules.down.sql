DROP FUNCTION public.alert_publish_rule(bigint, text, bigint, jsonb, jsonb, uuid, bigint, bigint);
ALTER TABLE public.alert_rules DROP CONSTRAINT alert_rules_head_version_fk;
DROP TABLE public.alert_rule_versions;
DROP TABLE public.alert_rules;
