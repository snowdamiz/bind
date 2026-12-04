CREATE TABLE public.dashboards (
    project_id bigint PRIMARY KEY REFERENCES public.projects (id) ON DELETE CASCADE,
    head_revision bigint
);

CREATE TABLE public.dashboard_revisions (
    project_id bigint NOT NULL REFERENCES public.dashboards (project_id) ON DELETE CASCADE,
    revision bigint NOT NULL CHECK (revision > 0),
    snapshot jsonb NOT NULL CHECK ((
        jsonb_typeof(snapshot) = 'object'
        AND jsonb_typeof(snapshot -> 'spec_version') = 'number'
        AND (snapshot ->> 'spec_version') COLLATE "C" ~ '^[1-9][0-9]*$'
        AND jsonb_typeof(snapshot -> 'pages') = 'array'
        AND jsonb_typeof(snapshot -> 'items') = 'array'
    ) IS TRUE),
    PRIMARY KEY (project_id, revision)
);

CREATE TABLE public.dashboard_changelog (
    project_id bigint NOT NULL,
    revision bigint NOT NULL,
    base_revision bigint,
    actor_kind text NOT NULL CHECK (actor_kind IN ('agent', 'chat', 'user')),
    actor_id text NOT NULL CHECK (btrim(actor_id) <> ''),
    trigger text NOT NULL CHECK (btrim(trigger) <> ''),
    summary text NOT NULL CHECK (btrim(summary) <> ''),
    changes jsonb NOT NULL CHECK (jsonb_typeof(changes) = 'array'),
    suggested integer NOT NULL CHECK (suggested >= 0),
    reverts_revision bigint CHECK (reverts_revision < revision),
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (project_id, revision),
    FOREIGN KEY (project_id, revision)
        REFERENCES public.dashboard_revisions (project_id, revision) ON DELETE CASCADE,
    FOREIGN KEY (project_id, base_revision)
        REFERENCES public.dashboard_changelog (project_id, revision),
    FOREIGN KEY (project_id, reverts_revision)
        REFERENCES public.dashboard_changelog (project_id, revision),
    CHECK (base_revision IS NOT DISTINCT FROM nullif(revision - 1, 0))
);

ALTER TABLE public.dashboards ADD CONSTRAINT dashboards_head_revision_fk
    FOREIGN KEY (project_id, head_revision)
    REFERENCES public.dashboard_changelog (project_id, revision);

ALTER TABLE public.dashboards ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.dashboards FORCE ROW LEVEL SECURITY;
CREATE POLICY dashboards_scope ON public.dashboards
    USING (project_id = nullif(current_setting('bind.project_id', true), '')::bigint);

ALTER TABLE public.dashboard_revisions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.dashboard_revisions FORCE ROW LEVEL SECURITY;
CREATE POLICY dashboard_revisions_scope ON public.dashboard_revisions
    USING (project_id = nullif(current_setting('bind.project_id', true), '')::bigint);

ALTER TABLE public.dashboard_changelog ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.dashboard_changelog FORCE ROW LEVEL SECURITY;
CREATE POLICY dashboard_changelog_scope ON public.dashboard_changelog
    USING (project_id = nullif(current_setting('bind.project_id', true), '')::bigint);

CREATE FUNCTION public.dashboard_publish_revision(
    p_project_id bigint,
    p_expected_head bigint,
    p_snapshot jsonb,
    p_actor_kind text,
    p_actor_id text,
    p_trigger text,
    p_summary text,
    p_changes jsonb,
    p_suggested integer DEFAULT 0,
    p_reverts_revision bigint DEFAULT NULL
) RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    locked_head bigint;
    next_revision bigint;
BEGIN
    IF p_project_id IS NULL OR p_project_id IS DISTINCT FROM
        nullif(current_setting('bind.project_id', true), '')::bigint THEN
        RAISE EXCEPTION 'dashboard publication requires matching project scope'
            USING ERRCODE = '42501';
    END IF;

    IF p_expected_head IS NULL THEN
        INSERT INTO public.dashboards (project_id) VALUES (p_project_id)
        ON CONFLICT (project_id) DO NOTHING;
    END IF;

    SELECT head_revision INTO locked_head
    FROM public.dashboards WHERE project_id = p_project_id
    FOR NO KEY UPDATE;

    IF NOT FOUND OR locked_head IS DISTINCT FROM p_expected_head THEN
        RAISE EXCEPTION 'dashboard head changed' USING ERRCODE = '55000';
    END IF;

    next_revision := coalesce(locked_head, 0) + 1;

    INSERT INTO public.dashboard_revisions (project_id, revision, snapshot)
    VALUES (p_project_id, next_revision, p_snapshot);

    INSERT INTO public.dashboard_changelog (
        project_id, revision, base_revision, actor_kind, actor_id, trigger,
        summary, changes, suggested, reverts_revision
    ) VALUES (
        p_project_id, next_revision, locked_head, p_actor_kind, p_actor_id, p_trigger,
        p_summary, p_changes, p_suggested, p_reverts_revision
    );

    UPDATE public.dashboards SET head_revision = next_revision WHERE project_id = p_project_id;
    RETURN next_revision;
END;
$$;

REVOKE ALL ON FUNCTION public.dashboard_publish_revision(
    bigint, bigint, jsonb, text, text, text, text, jsonb, integer, bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.dashboard_publish_revision(
    bigint, bigint, jsonb, text, text, text, text, jsonb, integer, bigint) TO bind_api, bind_worker;
GRANT SELECT ON public.dashboards, public.dashboard_revisions, public.dashboard_changelog
    TO bind_api, bind_worker;
