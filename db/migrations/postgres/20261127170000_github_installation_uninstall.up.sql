CREATE TABLE public.github_installation_uninstalls (
    installation_id bigint PRIMARY KEY REFERENCES public.github_installations (installation_id),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp()
);

-- Keep the exact checkout namespace after the project or link is deleted.
CREATE TABLE public.github_uninstall_targets (
    installation_id bigint NOT NULL REFERENCES public.github_installation_uninstalls (installation_id),
    org_id uuid NOT NULL,
    project_id bigint NOT NULL,
    repo_id bigint NOT NULL,
    checkout_claim xid8,
    checkout_completed_at timestamptz,
    PRIMARY KEY (installation_id, org_id, project_id, repo_id)
);

REVOKE ALL ON public.github_installation_uninstalls, public.github_uninstall_targets FROM PUBLIC;

-- Called with the installation locked. Scope the table owners' RLS reads and
-- writes to each target, and restore the caller's settings on function exit.
CREATE FUNCTION public.github_capture_uninstall(p_installation bigint, p_org uuid) RETURNS void
LANGUAGE plpgsql SET search_path = pg_catalog AS $$
DECLARE
    previous_project text := coalesce(current_setting('bind.project_id', true), '');
    target record;
BEGIN
    INSERT INTO public.github_installation_uninstalls (installation_id) VALUES (p_installation);
    IF p_org IS NULL THEN RETURN; END IF;

    FOR target IN
        SELECT link.project_id, link.repo_id
        FROM public.github_project_repositories AS link
        WHERE link.installation_id = p_installation ORDER BY link.project_id, link.repo_id
    LOOP
        PERFORM set_config('bind.project_id', target.project_id::text, true);
        -- Lock the parent before the GitHub link, matching its cascade order.
        -- An explicit unlink can win before the link lock is acquired.
        PERFORM FROM public.project_repositories
            WHERE (project_id, repo_id) = (target.project_id, target.repo_id) FOR UPDATE;
        IF NOT FOUND THEN CONTINUE; END IF;
        PERFORM FROM public.github_project_repositories
            WHERE (project_id, repo_id, installation_id) = (target.project_id, target.repo_id, p_installation)
            FOR UPDATE;
        IF NOT FOUND THEN CONTINUE; END IF;

        INSERT INTO public.github_uninstall_targets (installation_id, org_id, project_id, repo_id)
            VALUES (p_installation, p_org, target.project_id, target.repo_id);

        -- Freeze release insertion before retiring existing exact keys. Keep
        -- service settings and release tombstones across a new installation.
        PERFORM FROM public.services
            WHERE (project_id, repo_id) = (target.project_id, target.repo_id) ORDER BY service_id FOR UPDATE;
        UPDATE public.releases SET repo_id = NULL, commit_sha = NULL
            WHERE (project_id, repo_id) = (target.project_id, target.repo_id);
        UPDATE public.services SET repo_id = NULL
            WHERE (project_id, repo_id) = (target.project_id, target.repo_id);
        DELETE FROM public.project_repositories WHERE (project_id, repo_id) = (target.project_id, target.repo_id);
    END LOOP;
    PERFORM set_config('bind.project_id', previous_project, true);
END;
$$;

CREATE OR REPLACE FUNCTION public.github_observe_installation(p_installation bigint, p_status text) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
    previous_status text;
    installation_org uuid;
BEGIN
    IF p_installation IS NULL OR p_installation <= 0 OR p_status IS NULL
        OR p_status NOT IN ('unclaimed', 'active', 'suspended', 'revoked') THEN RETURN false; END IF;

    IF p_status <> 'active' THEN
        INSERT INTO public.github_installations (installation_id, status)
            VALUES (p_installation, CASE WHEN p_status = 'revoked' THEN 'unclaimed' ELSE p_status END)
            ON CONFLICT (installation_id) DO NOTHING;
    END IF;
    SELECT status, org_id INTO previous_status, installation_org FROM public.github_installations
        WHERE installation_id = p_installation FOR UPDATE;
    IF NOT FOUND OR (previous_status = 'revoked' AND p_status <> 'revoked') THEN RETURN false; END IF;

    IF p_status = 'revoked' AND previous_status <> 'revoked' THEN
        IF current_setting('transaction_isolation') <> 'read committed' THEN
            RAISE EXCEPTION 'terminal installation observation requires READ COMMITTED' USING ERRCODE = '25001';
        END IF;
        PERFORM public.github_capture_uninstall(p_installation, installation_org);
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

-- Trusted lifecycle integration supplies verified current terminal authority.
-- A receipt distinguishes an observed empty installation from a legacy revoke.
CREATE FUNCTION public.github_record_verified_uninstall(p_installation bigint) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
    IF NOT public.github_observe_installation(p_installation, 'revoked') THEN RETURN 'invalid'; END IF;
    IF EXISTS (SELECT FROM public.github_installation_uninstalls WHERE installation_id = p_installation) THEN
        RETURN 'recorded';
    END IF;
    RETURN 'legacy_revoked';
END;
$$;

CREATE FUNCTION public.github_uninstall_checkout_targets(p_installation bigint)
RETURNS TABLE (org_id uuid, project_id bigint, repo_id bigint, completed boolean)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
    SELECT target.org_id, target.project_id, target.repo_id, target.checkout_completed_at IS NOT NULL
    FROM public.github_uninstall_targets AS target WHERE target.installation_id = p_installation
    ORDER BY target.org_id, target.project_id, target.repo_id
$$;

-- Hold this row lock through the effect and acknowledgement. On rollback the
-- same target remains available for an idempotent retry.
CREATE FUNCTION public.github_lock_uninstall_checkout(p_installation bigint, p_org uuid, p_project bigint, p_repo bigint)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
    completed_at timestamptz;
BEGIN
    SELECT checkout_completed_at INTO completed_at FROM public.github_uninstall_targets
    WHERE (installation_id, org_id, project_id, repo_id) = (p_installation, p_org, p_project, p_repo)
    FOR UPDATE;
    IF NOT FOUND THEN RETURN 'missing'; END IF;
    IF completed_at IS NOT NULL THEN RETURN 'complete'; END IF;

    UPDATE public.github_uninstall_targets SET checkout_claim = pg_current_xact_id()
    WHERE (installation_id, org_id, project_id, repo_id) = (p_installation, p_org, p_project, p_repo);
    RETURN 'pending';
END;
$$;

CREATE FUNCTION public.github_finish_uninstall_checkout(p_installation bigint, p_org uuid, p_project bigint, p_repo bigint)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
    UPDATE public.github_uninstall_targets SET checkout_completed_at = clock_timestamp(), checkout_claim = NULL
    WHERE (installation_id, org_id, project_id, repo_id) = (p_installation, p_org, p_project, p_repo)
        AND checkout_completed_at IS NULL AND checkout_claim = pg_current_xact_id_if_assigned();
    RETURN FOUND;
END;
$$;

REVOKE ALL ON FUNCTION public.github_capture_uninstall(bigint, uuid),
    public.github_record_verified_uninstall(bigint), public.github_uninstall_checkout_targets(bigint),
    public.github_lock_uninstall_checkout(bigint, uuid, bigint, bigint),
    public.github_finish_uninstall_checkout(bigint, uuid, bigint, bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.github_record_verified_uninstall(bigint), public.github_uninstall_checkout_targets(bigint),
    public.github_lock_uninstall_checkout(bigint, uuid, bigint, bigint),
    public.github_finish_uninstall_checkout(bigint, uuid, bigint, bigint) TO bind_worker;
