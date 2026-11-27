CREATE TABLE public.dashboard_registry_epochs (
    project_id bigint PRIMARY KEY REFERENCES public.projects (id) ON DELETE CASCADE,
    epoch bigint NOT NULL DEFAULT 1 CHECK (epoch > 0)
);

ALTER TABLE public.projects NO FORCE ROW LEVEL SECURITY;
INSERT INTO public.dashboard_registry_epochs(project_id) SELECT id FROM public.projects;
ALTER TABLE public.projects FORCE ROW LEVEL SECURITY;

CREATE FUNCTION public.dashboard_init_registry_epoch() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
BEGIN
    INSERT INTO public.dashboard_registry_epochs(project_id) VALUES (NEW.id);
    RETURN NULL;
END;
$$;

CREATE TRIGGER dashboard_init_registry_epoch
    AFTER INSERT ON public.projects FOR EACH ROW EXECUTE FUNCTION public.dashboard_init_registry_epoch();

CREATE FUNCTION public.dashboard_bump_registry_epoch() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        UPDATE public.dashboard_registry_epochs SET epoch = epoch + 1 WHERE project_id = OLD.project_id;
    ELSIF TG_OP = 'UPDATE' THEN
        UPDATE public.dashboard_registry_epochs SET epoch = epoch + 1
        WHERE project_id IN (OLD.project_id, NEW.project_id);
    ELSE
        UPDATE public.dashboard_registry_epochs SET epoch = epoch + 1 WHERE project_id = NEW.project_id;
    END IF;
    RETURN NULL;
END;
$$;

DO $$
DECLARE
    table_name text;
BEGIN
    FOREACH table_name IN ARRAY ARRAY['registry_fields', 'registry_event_types', 'registry_entities',
        'registry_templates', 'registry_parser_specs', 'registry_live_versions', 'registry_project_snapshots']
    LOOP
        EXECUTE format('CREATE TRIGGER dashboard_bump_registry_epoch
            AFTER INSERT OR UPDATE OR DELETE ON public.%I FOR EACH ROW
            EXECUTE FUNCTION public.dashboard_bump_registry_epoch()', table_name);
    END LOOP;
END;
$$;

CREATE FUNCTION public.dashboard_user_can_edit(p_project bigint, p_user uuid) RETURNS boolean
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog
AS $$
    SELECT EXISTS (
        SELECT FROM public.projects AS project
        JOIN public.memberships AS member ON member.org_id = project.org_id
        WHERE project.id = p_project AND project.id = public.event_visibility_project()
          AND member.user_id = p_user AND member.role IN ('owner', 'admin', 'member')
          AND (project.access = 'org' OR member.role IN ('owner', 'admin'))
        FOR SHARE OF project, member
    )
$$;

CREATE FUNCTION public.dashboard_save_basis(p_project bigint)
RETURNS TABLE(registry_epoch bigint, deletion_epoch bigint, decision text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
AS $$
    SELECT registry.epoch, deletion.epoch, deletion.decision
    FROM public.dashboard_registry_epochs AS registry
    CROSS JOIN LATERAL public.deletion_read_snapshot(p_project) AS deletion
    WHERE registry.project_id = p_project AND registry.project_id = public.event_visibility_project()
$$;

-- Hold both authorities through the head CAS. Registry and journal writers
-- advance these rows in the same transaction as the corresponding changes.
CREATE FUNCTION public.dashboard_lock_save_basis(p_project bigint, p_registry bigint, p_deletion bigint)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    current_epoch bigint;
BEGIN
    IF p_project IS NULL OR p_project IS DISTINCT FROM public.event_visibility_project() THEN
        RETURN false;
    END IF;
    SELECT epoch INTO current_epoch FROM public.dashboard_registry_epochs
    WHERE project_id = p_project FOR SHARE;
    IF NOT FOUND OR current_epoch IS DISTINCT FROM p_registry THEN
        RETURN false;
    END IF;
    SELECT epoch INTO current_epoch FROM public.deletion_project_epochs
    WHERE project_id = p_project AND org_id = nullif(current_setting('bind.org_id', true), '')::uuid
    FOR SHARE;
    IF NOT FOUND OR current_epoch IS DISTINCT FROM p_deletion THEN
        RETURN false;
    END IF;
    RETURN EXISTS (
        SELECT FROM public.deletion_read_snapshot(p_project) AS current
        WHERE current.epoch = p_deletion AND current.decision = 'exclude_records'
          AND jsonb_array_length(current.rec_seqs) <= 1024
    );
END;
$$;

REVOKE ALL ON public.dashboard_registry_epochs FROM PUBLIC;
REVOKE ALL ON FUNCTION public.dashboard_init_registry_epoch(), public.dashboard_bump_registry_epoch(),
    public.dashboard_user_can_edit(bigint, uuid), public.dashboard_save_basis(bigint),
    public.dashboard_lock_save_basis(bigint, bigint, bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.dashboard_user_can_edit(bigint, uuid), public.dashboard_save_basis(bigint),
    public.dashboard_lock_save_basis(bigint, bigint, bigint) TO bind_api;
