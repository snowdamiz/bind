ALTER TABLE public.projects ADD CONSTRAINT projects_org_id_id_key UNIQUE (org_id, id);

CREATE TABLE public.teams (
    org_id uuid NOT NULL REFERENCES public.organizations (id) ON DELETE CASCADE,
    id uuid NOT NULL DEFAULT gen_random_uuid(),
    name text NOT NULL CHECK (btrim(name) <> ''),
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (org_id, id)
);

CREATE TABLE public.team_members (
    org_id uuid NOT NULL,
    team_id uuid NOT NULL,
    user_id uuid NOT NULL,
    PRIMARY KEY (org_id, team_id, user_id),
    FOREIGN KEY (org_id, team_id) REFERENCES public.teams (org_id, id) ON DELETE CASCADE,
    FOREIGN KEY (org_id, user_id) REFERENCES public.memberships (org_id, user_id) ON DELETE CASCADE
);

CREATE INDEX team_members_membership_idx ON public.team_members (org_id, user_id);

-- Raw nominations are independent facts, not effective roles. The current
-- projects.access and membership role determine their relevance at resolution.
CREATE TABLE public.project_member_nominations (
    org_id uuid NOT NULL,
    project_id bigint NOT NULL,
    user_id uuid NOT NULL,
    role text NOT NULL CHECK (role IN ('member', 'viewer')),
    PRIMARY KEY (org_id, project_id, user_id),
    FOREIGN KEY (org_id, project_id) REFERENCES public.projects (org_id, id) ON DELETE CASCADE,
    FOREIGN KEY (org_id, user_id) REFERENCES public.memberships (org_id, user_id) ON DELETE CASCADE
);

CREATE INDEX project_member_nominations_membership_idx
    ON public.project_member_nominations (org_id, user_id);

CREATE TABLE public.project_team_nominations (
    org_id uuid NOT NULL,
    project_id bigint NOT NULL,
    team_id uuid NOT NULL,
    role text NOT NULL CHECK (role IN ('member', 'viewer')),
    PRIMARY KEY (org_id, project_id, team_id),
    FOREIGN KEY (org_id, project_id) REFERENCES public.projects (org_id, id) ON DELETE CASCADE,
    FOREIGN KEY (org_id, team_id) REFERENCES public.teams (org_id, id) ON DELETE CASCADE
);

CREATE INDEX project_team_nominations_team_idx
    ON public.project_team_nominations (org_id, team_id);

ALTER TABLE public.teams ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.teams FORCE ROW LEVEL SECURITY;
CREATE POLICY teams_scope ON public.teams
    USING (org_id = nullif(current_setting('bind.org_id', true), '')::uuid);

ALTER TABLE public.team_members ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.team_members FORCE ROW LEVEL SECURITY;
CREATE POLICY team_members_scope ON public.team_members
    USING (org_id = nullif(current_setting('bind.org_id', true), '')::uuid);

ALTER TABLE public.project_member_nominations ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.project_member_nominations FORCE ROW LEVEL SECURITY;
CREATE POLICY project_member_nominations_scope ON public.project_member_nominations
    USING (org_id = nullif(current_setting('bind.org_id', true), '')::uuid);

ALTER TABLE public.project_team_nominations ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.project_team_nominations FORCE ROW LEVEL SECURITY;
CREATE POLICY project_team_nominations_scope ON public.project_team_nominations
    USING (org_id = nullif(current_setting('bind.org_id', true), '')::uuid);

-- Like the landed organization and membership tables, these tables remain
-- migration-owner only until the authorized service integration is qualified.
REVOKE ALL ON public.teams, public.team_members,
    public.project_member_nominations, public.project_team_nominations FROM PUBLIC;
