DROP FUNCTION public.dashboard_publish_revision(
    bigint, bigint, jsonb, text, text, text, text, jsonb, integer, bigint);
ALTER TABLE public.dashboards DROP CONSTRAINT dashboards_head_revision_fk;
DROP TABLE public.dashboard_changelog;
DROP TABLE public.dashboard_revisions;
DROP TABLE public.dashboards;
