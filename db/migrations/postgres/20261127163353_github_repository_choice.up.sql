ALTER TABLE public.github_installation_repositories
    ADD COLUMN full_name text,
    ADD COLUMN private boolean;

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
            OR jsonb_typeof(entry -> 'full_name') NOT IN ('string', 'null')
            OR jsonb_typeof(entry -> 'private') NOT IN ('boolean', 'null')
    ) THEN
        RAISE EXCEPTION 'invalid verified repository ID, default ref, or metadata' USING ERRCODE = '22023';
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
    INSERT INTO public.github_installation_repositories
        (installation_id, project_id, org_id, actor_id, repo_id, default_ref, full_name, private)
        SELECT p_installation, p_project, org, actor, (entry ->> 'repo_id')::bigint,
            entry ->> 'default_ref', entry ->> 'full_name', (entry ->> 'private')::boolean
        FROM jsonb_array_elements(p_repositories) AS repo(entry)
        ON CONFLICT (installation_id, project_id, actor_id, repo_id)
            DO UPDATE SET (default_ref, full_name, private) =
                (EXCLUDED.default_ref, EXCLUDED.full_name, EXCLUDED.private);
    RETURN true;
END;
$$;

-- Keep installation status and repository proof stable through the caller's transaction.
CREATE FUNCTION public.github_lock_repository_picker(p_project bigint, p_installation bigint) RETURNS uuid
LANGUAGE plpgsql SET search_path = pg_catalog AS $$
DECLARE
    org uuid := public.github_lock_project_manager(p_project);
BEGIN
    PERFORM FROM public.github_installations
        WHERE (installation_id, org_id, status) = (p_installation, org, 'active') FOR SHARE;
    IF NOT FOUND THEN RETURN NULL; END IF;
    RETURN org;
END;
$$;

CREATE FUNCTION public.github_repository_choices(p_project bigint, p_installation bigint)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
    org uuid := public.github_lock_repository_picker(p_project, p_installation);
    actor uuid := nullif(current_setting('bind.user_id', true), '')::uuid;
BEGIN
    IF org IS NULL THEN RETURN NULL; END IF;
    RETURN (
        SELECT jsonb_build_object('installation_id', p_installation::text, 'repositories',
            coalesce(jsonb_agg(jsonb_build_object(
                'repo_id', proof.repo_id::text, 'full_name', proof.full_name,
                'default_ref', proof.default_ref, 'private', proof.private,
                'linked', link.repo_id IS NOT NULL
            ) ORDER BY proof.repo_id), '[]'::jsonb))
        FROM public.github_installation_repositories AS proof
        LEFT JOIN public.github_project_repositories AS link USING (project_id, installation_id, repo_id)
        WHERE (proof.installation_id, proof.project_id, proof.org_id, proof.actor_id) =
            (p_installation, p_project, org, actor)
    );
END;
$$;

-- The caller enqueues a sync for every returned audit ID before committing.
CREATE FUNCTION public.github_choose_repositories(p_project bigint, p_installation bigint,
    p_repo_ids bigint[], p_client inet, p_agent text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
    org uuid := public.github_lock_repository_picker(p_project, p_installation);
    actor uuid := nullif(current_setting('bind.user_id', true), '')::uuid;
    receipt jsonb;
BEGIN
    IF org IS NULL OR p_repo_ids IS NULL
        OR coalesce(array_ndims(p_repo_ids), 1) <> 1
        OR cardinality(p_repo_ids) > 1000
        OR array_position(p_repo_ids, NULL) IS NOT NULL
        OR EXISTS (
            SELECT FROM unnest(p_repo_ids) AS requested(repo_id)
            WHERE NOT EXISTS (SELECT FROM public.github_installation_repositories AS proof
                WHERE (proof.installation_id, proof.project_id, proof.actor_id, proof.repo_id) =
                    (p_installation, p_project, actor, requested.repo_id))
        )
    THEN
        RETURN NULL;
    END IF;

    INSERT INTO public.project_repositories (project_id, repo_id)
        SELECT p_project, requested.repo_id FROM unnest(p_repo_ids) AS requested(repo_id)
        ON CONFLICT DO NOTHING;

    WITH chosen AS (
        SELECT requested.repo_id, min(requested.ordinal) AS ordinal
        FROM unnest(p_repo_ids) WITH ORDINALITY AS requested(repo_id, ordinal)
        GROUP BY requested.repo_id
    ), linked AS (
        INSERT INTO public.github_project_repositories (project_id, repo_id, installation_id, actor_id, release_refs)
        SELECT p_project, chosen.repo_id, p_installation, actor, '{}' FROM chosen
        ON CONFLICT (project_id, repo_id) DO NOTHING
        RETURNING repo_id
    ), audited AS (
        INSERT INTO public.audit_log (
            org_id, project_id, actor_type, actor_id, action, target_type, target_id,
            client_address, user_agent, metadata
        )
        SELECT org, p_project, 'user', actor::text, 'repo.connect', 'repository', linked.repo_id::text,
            p_client, left(p_agent, 1024),
            jsonb_build_object('installation_id', p_installation::text, 'default_ref', proof.default_ref)
        FROM linked
        JOIN public.github_installation_repositories AS proof
            ON (proof.installation_id, proof.project_id, proof.actor_id, proof.repo_id) =
                (p_installation, p_project, actor, linked.repo_id)
        RETURNING target_id, id
    )
    SELECT coalesce(jsonb_agg(jsonb_build_object(
        'repo_id', chosen.repo_id, 'default_ref', proof.default_ref, 'audit_id', audited.id
    ) ORDER BY chosen.ordinal), '[]'::jsonb) INTO receipt
    FROM chosen
    JOIN public.github_installation_repositories AS proof
        ON (proof.installation_id, proof.project_id, proof.actor_id, proof.repo_id) =
            (p_installation, p_project, actor, chosen.repo_id)
    LEFT JOIN audited ON audited.target_id = chosen.repo_id::text;
    RETURN receipt;
END;
$$;

REVOKE ALL ON FUNCTION public.github_lock_repository_picker(bigint, bigint),
    public.github_repository_choices(bigint, bigint),
    public.github_choose_repositories(bigint, bigint, bigint[], inet, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.github_repository_choices(bigint, bigint),
    public.github_choose_repositories(bigint, bigint, bigint[], inet, text) TO bind_api;
