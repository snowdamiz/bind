DROP FUNCTION public.github_choose_repositories(bigint, bigint, bigint[], inet, text);
DROP FUNCTION public.github_repository_choices(bigint, bigint);
DROP FUNCTION public.github_lock_repository_picker(bigint, bigint);

CREATE OR REPLACE FUNCTION public.github_record_verified_installation(p_project bigint, p_installation bigint, p_repositories jsonb)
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

ALTER TABLE public.github_installation_repositories DROP COLUMN full_name, DROP COLUMN private;
