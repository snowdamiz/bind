DROP FUNCTION public.dashboard_lock_save_basis(bigint, bigint, bigint);
DROP FUNCTION public.dashboard_save_basis(bigint);
DROP FUNCTION public.dashboard_user_can_edit(bigint, uuid);
DO $$
DECLARE
    table_name text;
BEGIN
    FOREACH table_name IN ARRAY ARRAY['registry_fields', 'registry_event_types', 'registry_entities',
        'registry_templates', 'registry_parser_specs', 'registry_live_versions', 'registry_project_snapshots']
    LOOP
        EXECUTE format('DROP TRIGGER dashboard_bump_registry_epoch ON public.%I', table_name);
    END LOOP;
END;
$$;
DROP FUNCTION public.dashboard_bump_registry_epoch();
DROP TRIGGER dashboard_init_registry_epoch ON public.projects;
DROP FUNCTION public.dashboard_init_registry_epoch();
DROP TABLE public.dashboard_registry_epochs;
