DROP TRIGGER field_stats_purge_top_values ON public.registry_fields;
DROP TRIGGER field_stats_purge_removed_field ON public.registry_fields;
DROP TRIGGER field_stats_invalidate_source ON public.event_generation_members;
DROP TRIGGER field_stats_invalidate_source ON public.event_generations;
DROP TRIGGER field_stats_invalidate_source ON public.registry_project_snapshots;
DROP TRIGGER field_stats_invalidate_source ON public.registry_live_versions;
DROP TRIGGER field_stats_invalidate_source ON public.registry_parser_specs;
DROP TRIGGER field_stats_invalidate_source ON public.registry_templates;
DROP TRIGGER field_stats_invalidate_source ON public.registry_fields;
DROP TRIGGER field_stats_invalidate_source ON public.registry_event_types;

DROP FUNCTION public.read_field_stats(bigint, text, bigint);
DROP FUNCTION public.publish_field_stats(bigint, text, bigint, bigint, bigint, jsonb, jsonb);
DROP FUNCTION public.field_stats_revision(bigint);
DROP FUNCTION public.field_stats_purge_top_values();
DROP FUNCTION public.field_stats_invalidate_source();
DROP TABLE public.field_stats;
DROP TABLE public.field_stats_heads;
DROP TABLE public.field_stats_sources;
