CREATE DOMAIN public.github_branch_ref AS text COLLATE "C"
    CHECK (VALUE LIKE 'refs/heads/_%'
        AND VALUE !~ '[[:cntrl:] ~^:?*]|//|[.][.]|@[{]|/[.]|[.]lock(/|$)|[./]$'
        AND strpos(VALUE, '[') = 0 AND strpos(VALUE, chr(92)) = 0);

ALTER TABLE public.projects ADD CONSTRAINT github_project_org_key UNIQUE (id, org_id);

CREATE TABLE public.github_organization_tombstones (
    org_id uuid PRIMARY KEY
);

CREATE FUNCTION public.github_tombstone_organization() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
    INSERT INTO public.github_organization_tombstones (org_id) VALUES (OLD.id) ON CONFLICT DO NOTHING;
    RETURN OLD;
END;
$$;

CREATE TRIGGER github_tombstone_organization BEFORE DELETE ON public.organizations
    FOR EACH ROW EXECUTE FUNCTION public.github_tombstone_organization();

-- Retain the original owner across revocation and organization deletion.
CREATE TABLE public.github_installations (
    installation_id bigint PRIMARY KEY CHECK (installation_id > 0),
    org_id uuid,
    status text NOT NULL CHECK (status IN ('unclaimed', 'active', 'suspended', 'revoked')),
    UNIQUE (installation_id, org_id),
    CHECK (status <> 'active' OR org_id IS NOT NULL),
    CHECK (status <> 'unclaimed' OR org_id IS NULL)
);

CREATE UNIQUE INDEX github_installations_live_owner ON public.github_installations (org_id)
    WHERE status <> 'revoked';

CREATE TABLE public.github_removed_repositories (
    installation_id bigint NOT NULL REFERENCES public.github_installations,
    repo_id bigint NOT NULL CHECK (repo_id > 0),
    PRIMARY KEY (installation_id, repo_id)
);

CREATE TABLE public.github_installation_repositories (
    installation_id bigint NOT NULL,
    project_id bigint NOT NULL,
    org_id uuid NOT NULL,
    actor_id uuid NOT NULL REFERENCES public.users ON DELETE CASCADE,
    repo_id bigint NOT NULL CHECK (repo_id > 0),
    default_ref public.github_branch_ref NOT NULL,
    PRIMARY KEY (installation_id, project_id, actor_id, repo_id),
    FOREIGN KEY (installation_id, org_id) REFERENCES public.github_installations (installation_id, org_id),
    FOREIGN KEY (project_id, org_id) REFERENCES public.projects (id, org_id) ON DELETE CASCADE
);

CREATE INDEX github_installation_repositories_repo ON public.github_installation_repositories (installation_id, repo_id);
CREATE INDEX github_installation_repositories_project ON public.github_installation_repositories (project_id);
CREATE INDEX github_installation_repositories_actor ON public.github_installation_repositories (actor_id);

CREATE TABLE public.github_project_repositories (
    project_id bigint NOT NULL,
    repo_id bigint NOT NULL,
    installation_id bigint NOT NULL,
    actor_id uuid NOT NULL,
    release_refs public.github_branch_ref[] NOT NULL,
    PRIMARY KEY (project_id, repo_id),
    FOREIGN KEY (project_id, repo_id) REFERENCES public.project_repositories ON DELETE CASCADE,
    FOREIGN KEY (installation_id, project_id, actor_id, repo_id)
        REFERENCES public.github_installation_repositories ON DELETE CASCADE,
    CHECK (cardinality(release_refs) = 0 OR (array_ndims(release_refs) = 1 AND array_position(release_refs, NULL) IS NULL))
);

CREATE INDEX github_project_repositories_install_repo ON public.github_project_repositories (installation_id, repo_id);

CREATE FUNCTION public.github_project_is_live(p_project bigint, p_org uuid) RETURNS boolean
LANGUAGE sql STABLE SET search_path = pg_catalog AS $$
    SELECT EXISTS (SELECT FROM public.deletion_project_epochs WHERE (project_id, org_id) = (p_project, p_org))
        AND public.gateway_accepts_project_keys(p_project)
        AND NOT EXISTS (SELECT FROM public.github_organization_tombstones WHERE org_id = p_org)
$$;

-- The authenticated API sets all three request scopes. Lock the organization
-- before its project and installation so parallel claims cannot race ownership.
CREATE FUNCTION public.github_lock_project_manager(p_project bigint) RETURNS uuid
LANGUAGE plpgsql SET search_path = pg_catalog AS $$
DECLARE
    org uuid := nullif(current_setting('bind.org_id', true), '')::uuid;
BEGIN
    IF p_project IS NULL OR p_project IS DISTINCT FROM public.event_visibility_project() THEN
        RETURN NULL;
    END IF;
    PERFORM FROM public.organizations WHERE id = org FOR NO KEY UPDATE;
    IF NOT FOUND THEN RETURN NULL; END IF;
    PERFORM FROM public.projects WHERE (id, org_id) = (p_project, org) FOR SHARE;
    IF NOT FOUND THEN RETURN NULL; END IF;
    PERFORM FROM public.memberships WHERE org_id = org AND role IN ('owner', 'admin')
        AND user_id = nullif(current_setting('bind.user_id', true), '')::uuid FOR SHARE;
    IF NOT FOUND THEN RETURN NULL; END IF;
    PERFORM FROM public.deletion_project_epochs WHERE (project_id, org_id) = (p_project, org) FOR SHARE;
    IF NOT FOUND OR NOT public.github_project_is_live(p_project, org) THEN RETURN NULL; END IF;
    RETURN org;
END;
$$;

CREATE FUNCTION public.github_record_verified_installation(p_project bigint, p_installation bigint, p_repositories jsonb)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
    org uuid := public.github_lock_project_manager(p_project);
    actor uuid := nullif(current_setting('bind.user_id', true), '')::uuid;
    installation public.github_installations%ROWTYPE;
BEGIN
    IF org IS NULL OR p_installation IS NULL OR p_installation <= 0 THEN RETURN false; END IF;
    IF jsonb_typeof(p_repositories) IS DISTINCT FROM 'array' THEN
        RAISE EXCEPTION 'expected a verified repository array' USING ERRCODE = '22023';
    END IF;
    IF EXISTS (
        SELECT FROM jsonb_array_elements(p_repositories) AS repo(entry)
        WHERE jsonb_typeof(entry -> 'repo_id') IS DISTINCT FROM 'string'
            OR (entry ->> 'repo_id') COLLATE "C" !~ '^[1-9][0-9]{0,18}$'
            OR jsonb_typeof(entry -> 'default_ref') IS DISTINCT FROM 'string'
    ) THEN
        RAISE EXCEPTION 'expected verified repositories with decimal ID strings and default refs' USING ERRCODE = '22023';
    END IF;

    IF EXISTS (SELECT FROM public.github_installations WHERE org_id = org
        AND installation_id <> p_installation AND status <> 'revoked') THEN
        RETURN false;
    END IF;

    INSERT INTO public.github_installations (installation_id, status) VALUES (p_installation, 'unclaimed')
        ON CONFLICT (installation_id) DO NOTHING;
    SELECT * INTO STRICT installation FROM public.github_installations WHERE installation_id = p_installation FOR UPDATE;
    IF installation.status NOT IN ('unclaimed', 'active')
        OR (installation.org_id IS NOT NULL AND installation.org_id <> org)
        OR EXISTS (SELECT FROM jsonb_array_elements(p_repositories) AS repo(entry)
            JOIN public.github_removed_repositories AS removed
              ON (removed.installation_id, removed.repo_id) = (p_installation, (entry ->> 'repo_id')::bigint))
    THEN
        RETURN false;
    END IF;

    UPDATE public.github_installations SET (org_id, status) = (org, 'active')
        WHERE installation_id = p_installation AND status = 'unclaimed';
    DELETE FROM public.github_installation_repositories AS proof
        WHERE (proof.installation_id, proof.project_id, proof.actor_id) = (p_installation, p_project, actor)
            AND NOT EXISTS (SELECT FROM jsonb_array_elements(p_repositories) AS repo(entry)
                WHERE (entry ->> 'repo_id')::bigint = proof.repo_id);
    INSERT INTO public.github_installation_repositories (installation_id, project_id, org_id, actor_id, repo_id, default_ref)
        SELECT p_installation, p_project, org, actor, (entry ->> 'repo_id')::bigint, entry ->> 'default_ref'
        FROM jsonb_array_elements(p_repositories) AS repo(entry)
        ON CONFLICT (installation_id, project_id, actor_id, repo_id)
            DO UPDATE SET default_ref = EXCLUDED.default_ref;
    RETURN true;
END;
$$;

CREATE FUNCTION public.github_verified_repositories(p_project bigint, p_installation bigint)
RETURNS TABLE (repo_id bigint, default_ref text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
    org uuid := public.github_lock_project_manager(p_project);
BEGIN
    RETURN QUERY SELECT proof.repo_id, proof.default_ref::text
    FROM public.github_installation_repositories AS proof
    JOIN public.github_installations AS install USING (installation_id)
    WHERE (proof.project_id, proof.org_id, proof.installation_id) = (p_project, org, p_installation)
        AND proof.actor_id = nullif(current_setting('bind.user_id', true), '')::uuid
        AND install.status = 'active'
    ORDER BY proof.repo_id;
END;
$$;

CREATE FUNCTION public.github_link_repository(
    p_project bigint, p_installation bigint, p_repo bigint, p_release_refs text[] DEFAULT '{}'
) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
    org uuid := public.github_lock_project_manager(p_project);
    actor uuid := nullif(current_setting('bind.user_id', true), '')::uuid;
BEGIN
    PERFORM FROM public.github_installations WHERE (installation_id, org_id, status) = (p_installation, org, 'active')
        FOR UPDATE;
    IF NOT FOUND OR NOT EXISTS (SELECT FROM public.github_installation_repositories
        WHERE (installation_id, project_id, actor_id, repo_id) = (p_installation, p_project, actor, p_repo)) THEN
        RETURN false;
    END IF;

    INSERT INTO public.project_repositories (project_id, repo_id) VALUES (p_project, p_repo) ON CONFLICT DO NOTHING;
    INSERT INTO public.github_project_repositories (project_id, repo_id, installation_id, actor_id, release_refs)
        VALUES (p_project, p_repo, p_installation, actor, p_release_refs::public.github_branch_ref[])
        ON CONFLICT (project_id, repo_id) DO UPDATE
        SET (installation_id, actor_id, release_refs) = (EXCLUDED.installation_id, EXCLUDED.actor_id, EXCLUDED.release_refs);
    RETURN true;
END;
$$;

CREATE FUNCTION public.github_unlink_repository(p_project bigint, p_repo bigint) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
    org uuid := public.github_lock_project_manager(p_project);
BEGIN
    IF org IS NULL THEN RETURN false; END IF;
    DELETE FROM public.github_project_repositories WHERE (project_id, repo_id) = (p_project, p_repo);
    RETURN FOUND;
END;
$$;

-- Only verified user OAuth can claim an installation. A revoked ID is terminal.
CREATE FUNCTION public.github_observe_installation(p_installation bigint, p_status text) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
    previous_status text;
BEGIN
    IF p_installation IS NULL OR p_installation <= 0 OR p_status IS NULL
        OR p_status NOT IN ('unclaimed', 'active', 'suspended', 'revoked') THEN RETURN false; END IF;

    IF p_status <> 'active' THEN
        INSERT INTO public.github_installations (installation_id, status) VALUES (p_installation, p_status)
            ON CONFLICT (installation_id) DO NOTHING;
    END IF;
    SELECT status INTO previous_status FROM public.github_installations WHERE installation_id = p_installation FOR UPDATE;
    IF NOT FOUND OR (previous_status = 'revoked' AND p_status <> 'revoked') THEN RETURN false; END IF;

    IF p_status = 'revoked' THEN
        UPDATE public.github_installations SET status = 'revoked' WHERE installation_id = p_installation;
        DELETE FROM public.github_installation_repositories WHERE installation_id = p_installation;
    ELSIF p_status = 'suspended' THEN
        UPDATE public.github_installations SET status = 'suspended' WHERE installation_id = p_installation;
    ELSIF p_status = 'active' AND previous_status = 'suspended' THEN
        UPDATE public.github_installations SET status = CASE WHEN org_id IS NULL THEN 'unclaimed' ELSE 'active' END
            WHERE installation_id = p_installation;
    END IF;
    RETURN true;
END;
$$;

CREATE FUNCTION public.github_observe_repository(p_installation bigint, p_repo bigint, p_present boolean) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
    IF p_installation IS NULL OR p_installation <= 0 OR p_repo IS NULL OR p_repo <= 0 OR p_present IS NULL THEN
        RETURN false;
    END IF;
    IF NOT p_present THEN
        INSERT INTO public.github_installations (installation_id, status) VALUES (p_installation, 'unclaimed')
            ON CONFLICT (installation_id) DO NOTHING;
    END IF;
    PERFORM FROM public.github_installations WHERE installation_id = p_installation AND status <> 'revoked' FOR UPDATE;
    IF NOT FOUND THEN RETURN false; END IF;

    IF p_present THEN
        DELETE FROM public.github_removed_repositories WHERE (installation_id, repo_id) = (p_installation, p_repo);
    ELSE
        INSERT INTO public.github_removed_repositories (installation_id, repo_id) VALUES (p_installation, p_repo)
            ON CONFLICT DO NOTHING;
        DELETE FROM public.github_installation_repositories WHERE (installation_id, repo_id) = (p_installation, p_repo);
    END IF;
    RETURN true;
END;
$$;

CREATE FUNCTION public.github_tracked_projects(p_installation bigint, p_repo bigint, p_ref text)
RETURNS TABLE (project_id bigint, org_id uuid) LANGUAGE sql STABLE SET search_path = pg_catalog AS $$
    SELECT proof.project_id, proof.org_id
    FROM public.github_project_repositories AS link
    JOIN public.github_installation_repositories AS proof USING (installation_id, project_id, actor_id, repo_id)
    JOIN public.github_installations AS install USING (installation_id)
    WHERE (link.installation_id, link.repo_id, install.status) = (p_installation, p_repo, 'active')
        AND (p_ref COLLATE "C" = proof.default_ref OR p_ref COLLATE "C" = ANY(link.release_refs))
        AND public.github_project_is_live(proof.project_id, proof.org_id)
$$;

CREATE FUNCTION public.github_webhook_tracks_branch(p_installation bigint, p_repo bigint, p_ref text) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
    SELECT EXISTS (SELECT FROM public.github_tracked_projects(p_installation, p_repo, p_ref))
$$;

CREATE FUNCTION public.github_worker_tracks_branch(p_project bigint, p_installation bigint, p_repo bigint, p_ref text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
    SELECT EXISTS (SELECT FROM public.github_tracked_projects(p_installation, p_repo, p_ref) AS scope
        WHERE scope.project_id = p_project AND p_project = nullif(current_setting('bind.project_id', true), '')::bigint
            AND scope.org_id = nullif(current_setting('bind.org_id', true), '')::uuid)
$$;

REVOKE ALL ON public.github_organization_tombstones, public.github_installations, public.github_removed_repositories,
    public.github_installation_repositories, public.github_project_repositories FROM PUBLIC;
REVOKE ALL ON FUNCTION public.github_tombstone_organization(), public.github_project_is_live(bigint, uuid),
    public.github_lock_project_manager(bigint), public.github_tracked_projects(bigint, bigint, text),
    public.github_record_verified_installation(bigint, bigint, jsonb), public.github_verified_repositories(bigint, bigint),
    public.github_link_repository(bigint, bigint, bigint, text[]), public.github_unlink_repository(bigint, bigint),
    public.github_observe_installation(bigint, text), public.github_observe_repository(bigint, bigint, boolean),
    public.github_webhook_tracks_branch(bigint, bigint, text),
    public.github_worker_tracks_branch(bigint, bigint, bigint, text) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION public.github_webhook_tracks_branch(bigint, bigint, text),
    public.github_record_verified_installation(bigint, bigint, jsonb), public.github_verified_repositories(bigint, bigint),
    public.github_link_repository(bigint, bigint, bigint, text[]), public.github_unlink_repository(bigint, bigint) TO bind_api;
GRANT EXECUTE ON FUNCTION public.github_worker_tracks_branch(bigint, bigint, bigint, text),
    public.github_observe_installation(bigint, text), public.github_observe_repository(bigint, bigint, boolean) TO bind_worker;
