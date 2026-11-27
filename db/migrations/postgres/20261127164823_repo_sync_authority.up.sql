-- Defaults give existing rows a generation without changing live link semantics.
ALTER TABLE public.github_installations
    ADD COLUMN repo_sync_generation uuid NOT NULL DEFAULT gen_random_uuid();
ALTER TABLE public.github_installation_repositories
    ADD COLUMN repo_sync_generation uuid NOT NULL DEFAULT gen_random_uuid();
ALTER TABLE public.github_project_repositories
    ADD COLUMN repo_sync_generation uuid NOT NULL DEFAULT gen_random_uuid();

CREATE FUNCTION public.github_rotate_repo_sync_generation() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog AS $$
BEGIN
    NEW.repo_sync_generation := gen_random_uuid();
    RETURN NEW;
END;
$$;

CREATE TRIGGER github_installation_repo_sync_generation
    BEFORE UPDATE ON public.github_installations FOR EACH ROW
    WHEN ((OLD.installation_id, OLD.org_id, OLD.status)
        IS DISTINCT FROM (NEW.installation_id, NEW.org_id, NEW.status))
    EXECUTE FUNCTION public.github_rotate_repo_sync_generation();

CREATE TRIGGER github_proof_repo_sync_generation
    BEFORE UPDATE ON public.github_installation_repositories FOR EACH ROW
    WHEN ((OLD.installation_id, OLD.project_id, OLD.org_id, OLD.actor_id, OLD.repo_id,
           OLD.default_ref, OLD.full_name, OLD.private)
        IS DISTINCT FROM (NEW.installation_id, NEW.project_id, NEW.org_id, NEW.actor_id, NEW.repo_id,
                          NEW.default_ref, NEW.full_name, NEW.private))
    EXECUTE FUNCTION public.github_rotate_repo_sync_generation();

CREATE TRIGGER github_link_repo_sync_generation
    BEFORE UPDATE ON public.github_project_repositories FOR EACH ROW
    WHEN ((OLD.project_id, OLD.repo_id, OLD.installation_id, OLD.actor_id, OLD.release_refs)
        IS DISTINCT FROM (NEW.project_id, NEW.repo_id, NEW.installation_id, NEW.actor_id, NEW.release_refs))
    EXECUTE FUNCTION public.github_rotate_repo_sync_generation();

-- The verified proof's foreign keys bind the link to a real project in the
-- installation's organization. The legacy project_repositories anchor alone
-- grants no authority. Match the pair before enumerating tracked refs.
CREATE FUNCTION public.github_repo_sync_targets(
    p_installation bigint, p_repo bigint, p_project bigint, p_ref text,
    p_after_project bigint, p_after_ref text, p_limit integer
) RETURNS TABLE (
    project_id bigint, org_id uuid, full_name text, git_ref text, is_default boolean, is_release boolean,
    deletion_epoch bigint, generation text
)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
    SELECT link.project_id, proof.org_id, proof.full_name, tracked.git_ref, tracked.is_default, tracked.is_release,
           journal.epoch,
           encode(sha256(convert_to(jsonb_build_array(install.repo_sync_generation, proof.repo_sync_generation,
               link.repo_sync_generation, tracked.git_ref)::text, 'UTF8')), 'hex')
    FROM public.github_project_repositories AS link
    JOIN public.github_installation_repositories AS proof USING (installation_id, project_id, actor_id, repo_id)
    JOIN public.github_installations AS install USING (installation_id, org_id)
    JOIN public.deletion_project_epochs AS journal USING (project_id, org_id)
    CROSS JOIN LATERAL (
        SELECT refs.git_ref, bool_or(refs.is_default) AS is_default, bool_or(refs.is_release) AS is_release
        FROM (
            SELECT proof.default_ref::text COLLATE "C" AS git_ref, true AS is_default, false AS is_release
            UNION ALL
            SELECT unnest(link.release_refs)::text COLLATE "C", false, true
        ) AS refs
        WHERE p_ref IS NULL OR refs.git_ref = p_ref COLLATE "C"
        GROUP BY refs.git_ref
    ) AS tracked
    WHERE (link.installation_id, link.repo_id, install.status) = (p_installation, p_repo, 'active')
        AND (p_project IS NULL OR link.project_id = p_project)
        AND NOT EXISTS (SELECT FROM public.github_removed_repositories AS removed
            WHERE (removed.installation_id, removed.repo_id) = (p_installation, p_repo))
        AND public.github_project_is_live(link.project_id, proof.org_id)
        AND (link.project_id, tracked.git_ref) > (p_after_project, p_after_ref COLLATE "C")
    ORDER BY link.project_id, tracked.git_ref
    LIMIT greatest(0, least(coalesce(p_limit, 0), 256))
$$;

CREATE FUNCTION public.github_lock_repo_sync_target(
    p_project bigint, p_org uuid, p_installation bigint, p_repo bigint, p_ref text,
    p_epoch bigint, p_generation text
) RETURNS boolean
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
    IF p_project IS NULL OR p_org IS NULL OR p_ref IS NULL
        OR p_project IS DISTINCT FROM nullif(current_setting('bind.project_id', true), '')::bigint
        OR p_org IS DISTINCT FROM nullif(current_setting('bind.org_id', true), '')::uuid
    THEN
        RETURN false;
    END IF;

    -- Match GitHub management (org, project, journal, installation) and
    -- deletion (journal before raw tombstone). Lifecycle and actor cascades
    -- take the proof before the GitHub link. The anchor also guards cascades
    -- and is needed by the index snapshot write in this transaction.
    PERFORM FROM public.organizations WHERE id = p_org FOR SHARE;
    IF NOT FOUND THEN RETURN false; END IF;
    PERFORM FROM public.projects WHERE (id, org_id) = (p_project, p_org) FOR SHARE;
    IF NOT FOUND THEN RETURN false; END IF;
    PERFORM FROM public.deletion_project_epochs
        WHERE (project_id, org_id, epoch) = (p_project, p_org, p_epoch) FOR SHARE;
    IF NOT FOUND THEN RETURN false; END IF;
    PERFORM FROM public.loader_raw_project_states WHERE project_id = p_project FOR SHARE;
    PERFORM FROM public.github_installations
        WHERE (installation_id, org_id, status) = (p_installation, p_org, 'active') FOR SHARE;
    IF NOT FOUND THEN RETURN false; END IF;
    PERFORM FROM public.project_repositories WHERE (project_id, repo_id) = (p_project, p_repo) FOR KEY SHARE;
    IF NOT FOUND THEN RETURN false; END IF;
    PERFORM FROM public.github_installation_repositories AS proof
        JOIN public.github_project_repositories AS link USING (installation_id, project_id, actor_id, repo_id)
        WHERE (link.project_id, link.installation_id, link.repo_id, proof.org_id) =
              (p_project, p_installation, p_repo, p_org)
        FOR SHARE OF proof;
    IF NOT FOUND THEN RETURN false; END IF;
    PERFORM FROM public.github_project_repositories AS link
        WHERE (link.project_id, link.installation_id, link.repo_id) = (p_project, p_installation, p_repo) FOR SHARE;
    IF NOT FOUND THEN RETURN false; END IF;

    -- Take a fresh view after lock waits. The installation and journal locks
    -- also fence new removal and deletion tombstones through caller commit.
    RETURN EXISTS (
        SELECT FROM public.github_repo_sync_targets(p_installation, p_repo, p_project, p_ref, 0, '', 1) AS target
        WHERE (target.org_id, target.deletion_epoch) = (p_org, p_epoch)
            AND target.generation COLLATE "C" = p_generation COLLATE "C"
    );
END;
$$;

REVOKE ALL ON FUNCTION public.github_rotate_repo_sync_generation(),
    public.github_repo_sync_targets(bigint, bigint, bigint, text, bigint, text, integer),
    public.github_lock_repo_sync_target(bigint, uuid, bigint, bigint, text, bigint, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.github_repo_sync_targets(bigint, bigint, bigint, text, bigint, text, integer),
    public.github_lock_repo_sync_target(bigint, uuid, bigint, bigint, text, bigint, text) TO bind_worker;
