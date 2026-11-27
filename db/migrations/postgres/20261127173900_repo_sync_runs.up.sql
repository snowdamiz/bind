CREATE TABLE public.repo_sync_refs (
    project_id bigint NOT NULL,
    repo_id bigint NOT NULL,
    git_ref text COLLATE "C" NOT NULL,
    admitted_ticket bigint NOT NULL DEFAULT 0,
    current_revision bigint,
    PRIMARY KEY (project_id, repo_id, git_ref),
    FOREIGN KEY (project_id, repo_id)
        REFERENCES public.github_project_repositories (project_id, repo_id) ON DELETE CASCADE
);

CREATE TABLE public.repo_sync_observations (
    ticket bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    project_id bigint NOT NULL,
    repo_id bigint NOT NULL,
    git_ref text COLLATE "C" NOT NULL,
    org_id uuid NOT NULL,
    installation_id bigint NOT NULL,
    deletion_epoch bigint NOT NULL,
    generation text COLLATE "C" NOT NULL,
    context_digest bytea NOT NULL,
    reserved_xid xid8 NOT NULL DEFAULT pg_current_xact_id(),
    observed_head public.repo_git_sha,
    extractor_version integer,
    revision bigint,
    FOREIGN KEY (project_id, repo_id, git_ref)
        REFERENCES public.repo_sync_refs ON DELETE CASCADE
);

CREATE INDEX repo_sync_observations_ref ON public.repo_sync_observations (project_id, repo_id, git_ref);

CREATE TABLE public.repo_sync_runs (
    revision bigint PRIMARY KEY,
    project_id bigint NOT NULL,
    repo_id bigint NOT NULL,
    git_ref text COLLATE "C" NOT NULL,
    org_id uuid NOT NULL,
    installation_id bigint NOT NULL,
    deletion_epoch bigint NOT NULL,
    generation text COLLATE "C" NOT NULL,
    head_sha public.repo_git_sha NOT NULL,
    extractor_version integer NOT NULL CHECK (extractor_version > 0),
    base_revision bigint,
    state text NOT NULL DEFAULT 'active' CHECK (state IN ('active', 'cancelled', 'superseded', 'accepted')),
    accepted_sha public.repo_git_sha,
    inventory_digest text COLLATE "C" CHECK (inventory_digest ~ '^[0-9a-f]{64}$'),
    resolution_digest text COLLATE "C" CHECK (resolution_digest ~ '^[0-9a-f]{64}$'),
    FOREIGN KEY (project_id, repo_id, git_ref)
        REFERENCES public.repo_sync_refs ON DELETE CASCADE,
    FOREIGN KEY (project_id, repo_id, accepted_sha, extractor_version)
        REFERENCES public.repo_snapshots (project_id, repo_id, commit_sha, extractor_version) ON DELETE CASCADE,
    CHECK ((state = 'accepted') = (accepted_sha IS NOT NULL)),
    CHECK ((state = 'accepted') = (inventory_digest IS NOT NULL)),
    CHECK ((state = 'accepted') = (resolution_digest IS NOT NULL)),
    CHECK (accepted_sha IS NULL OR accepted_sha = head_sha)
);

CREATE INDEX repo_sync_runs_ref ON public.repo_sync_runs (project_id, repo_id, git_ref, revision DESC);
CREATE INDEX repo_sync_runs_manifest ON public.repo_sync_runs (project_id, repo_id, accepted_sha, extractor_version)
    WHERE accepted_sha IS NOT NULL;

CREATE VIEW public.repo_sync_run_result AS
SELECT run.revision, run.project_id, run.org_id, run.installation_id, run.repo_id,
       run.git_ref, run.deletion_epoch, run.generation, run.head_sha, run.extractor_version, run.state,
       base.revision AS base_revision, base.head_sha AS base_head_sha,
       run.inventory_digest, run.resolution_digest
FROM public.repo_sync_runs AS run
LEFT JOIN public.repo_sync_runs AS base ON base.revision = run.base_revision AND base.state = 'accepted';

-- Called by the owner functions. Bind the live Jobs lease to this exact target
-- before taking a ref lock. A push's ref and SHA are delivery hints.
CREATE FUNCTION public.repo_sync_require_origin(
    p_context jsonb, p_project bigint, p_org uuid, p_installation bigint, p_repo bigint,
    p_ref text, p_epoch bigint, p_generation text
) RETURNS void
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    args jsonb := p_context->'args';
BEGIN
    IF jsonb_typeof(args) IS DISTINCT FROM 'object'
       OR jsonb_typeof(args->'installation_id') IS DISTINCT FROM 'number'
       OR args->>'installation_id' IS DISTINCT FROM p_installation::text
       OR jsonb_typeof(args->'repository_id') IS DISTINCT FROM 'number'
       OR args->>'repository_id' IS DISTINCT FROM p_repo::text
       OR jsonb_typeof(args->'ref') IS DISTINCT FROM 'string'
       OR (args->>'ref') COLLATE "C" !~ '^refs/heads/.+'
       OR (CASE WHEN args ? 'project_id' THEN
              jsonb_typeof(args->'project_id') IS DISTINCT FROM 'number'
              OR args->>'project_id' IS DISTINCT FROM p_project::text
              OR (args->>'ref') COLLATE "C" IS DISTINCT FROM p_ref COLLATE "C"
              OR args ? 'head_sha'
           ELSE jsonb_typeof(args->'head_sha') IS DISTINCT FROM 'string'
              OR (args->>'head_sha') COLLATE "C" !~ '^[0-9a-f]{40}$'
          END)
    THEN
        RAISE EXCEPTION 'repo.sync job does not select this target' USING ERRCODE = '42501';
    END IF;
    IF NOT public.github_lock_repo_sync_target(p_project, p_org, p_installation, p_repo, p_ref, p_epoch, p_generation) THEN
        RAISE EXCEPTION 'repo.sync target is no longer authoritative' USING ERRCODE = '42501';
    END IF;
    IF NOT public.lock_repo_sync_index_attempt(p_context) THEN
        RAISE EXCEPTION 'repo.sync attempt no longer owns its lease' USING ERRCODE = '42501';
    END IF;
END;
$$;

CREATE FUNCTION public.repo_sync_reserve_observation(
    p_context jsonb, p_project bigint, p_org uuid, p_installation bigint, p_repo bigint,
    p_ref text, p_epoch bigint, p_generation text
) RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    reserved bigint;
BEGIN
    PERFORM public.repo_sync_require_origin(
        p_context, p_project, p_org, p_installation, p_repo, p_ref, p_epoch, p_generation);
    INSERT INTO public.repo_sync_refs (project_id, repo_id, git_ref)
        VALUES (p_project, p_repo, p_ref) ON CONFLICT DO NOTHING;
    PERFORM FROM public.repo_sync_refs
        WHERE (project_id, repo_id, git_ref) = (p_project, p_repo, p_ref COLLATE "C") FOR UPDATE;
    INSERT INTO public.repo_sync_observations
        (project_id, repo_id, git_ref, org_id, installation_id, deletion_epoch, generation, context_digest)
        VALUES (p_project, p_repo, p_ref, p_org, p_installation, p_epoch, p_generation,
                sha256(convert_to(p_context::text, 'UTF8')))
        RETURNING ticket INTO reserved;
    IF NOT public.lock_repo_sync_index_attempt(p_context) THEN
        RAISE EXCEPTION 'repo.sync attempt no longer owns its lease' USING ERRCODE = '42501';
    END IF;
    RETURN reserved;
END;
$$;

CREATE FUNCTION public.repo_sync_admit_observation(
    p_context jsonb, p_ticket bigint, p_head public.repo_git_sha, p_version integer,
    p_project bigint, p_org uuid, p_installation bigint, p_repo bigint, p_ref text, p_epoch bigint, p_generation text
) RETURNS SETOF public.repo_sync_run_result
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    ref public.repo_sync_refs%ROWTYPE;
    observation public.repo_sync_observations%ROWTYPE;
    current_run public.repo_sync_runs%ROWTYPE;
    base bigint;
    admitted_revision bigint;
BEGIN
    IF p_head IS NULL OR p_version IS NULL OR p_version <= 0 THEN
        RAISE EXCEPTION 'repo.sync requires a head and positive extractor version' USING ERRCODE = '22023';
    END IF;
    PERFORM public.repo_sync_require_origin(
        p_context, p_project, p_org, p_installation, p_repo, p_ref, p_epoch, p_generation);
    SELECT * INTO ref FROM public.repo_sync_refs
        WHERE (project_id, repo_id, git_ref) = (p_project, p_repo, p_ref COLLATE "C") FOR UPDATE;
    SELECT * INTO observation FROM public.repo_sync_observations
        WHERE ticket = p_ticket AND (project_id, repo_id, git_ref, org_id, installation_id, deletion_epoch, generation) =
            (p_project, p_repo, p_ref COLLATE "C", p_org, p_installation, p_epoch, p_generation COLLATE "C")
            AND context_digest = sha256(convert_to(p_context::text, 'UTF8'))
            AND reserved_xid <> pg_current_xact_id();
    IF NOT FOUND THEN
        RAISE EXCEPTION 'repo.sync requires a committed observation ticket for this attempt and target' USING ERRCODE = '42501';
    END IF;

    IF observation.observed_head IS NOT NULL THEN
        IF (observation.observed_head, observation.extractor_version) IS DISTINCT FROM (p_head, p_version) THEN
            RAISE EXCEPTION 'repo.sync observation ticket already has a different result' USING ERRCODE = '22023';
        END IF;
        IF observation.revision IS DISTINCT FROM ref.current_revision THEN RETURN; END IF;
        admitted_revision := observation.revision;
    ELSE
        SELECT * INTO current_run FROM public.repo_sync_runs WHERE revision = ref.current_revision;
        IF FOUND AND (current_run.org_id, current_run.installation_id, current_run.deletion_epoch,
                current_run.generation, current_run.head_sha, current_run.extractor_version) =
                (p_org, p_installation, p_epoch, p_generation COLLATE "C", p_head, p_version) THEN
            admitted_revision := current_run.revision;
        ELSIF p_ticket > ref.admitted_ticket THEN
            SELECT revision INTO base FROM public.repo_sync_runs
                WHERE (project_id, repo_id, git_ref, org_id, installation_id, deletion_epoch, generation, extractor_version) =
                    (p_project, p_repo, p_ref COLLATE "C", p_org, p_installation, p_epoch, p_generation COLLATE "C", p_version)
                    AND state = 'accepted'
                ORDER BY revision DESC LIMIT 1;
            UPDATE public.repo_sync_runs SET state = 'superseded'
                WHERE revision = ref.current_revision AND state = 'active';
            INSERT INTO public.repo_sync_runs
                (revision, project_id, repo_id, git_ref, org_id, installation_id, deletion_epoch,
                 generation, head_sha, extractor_version, base_revision)
                VALUES (p_ticket, p_project, p_repo, p_ref, p_org, p_installation, p_epoch,
                        p_generation, p_head, p_version, base);
            admitted_revision := p_ticket;
        END IF;
        IF p_ticket > ref.admitted_ticket THEN
            UPDATE public.repo_sync_refs SET admitted_ticket = p_ticket, current_revision = admitted_revision
                WHERE (project_id, repo_id, git_ref) = (p_project, p_repo, p_ref COLLATE "C");
        END IF;
        UPDATE public.repo_sync_observations
            SET observed_head = p_head, extractor_version = p_version, revision = admitted_revision WHERE ticket = p_ticket;
    END IF;
    IF NOT public.lock_repo_sync_index_attempt(p_context) THEN
        RAISE EXCEPTION 'repo.sync attempt no longer owns its lease' USING ERRCODE = '42501';
    END IF;
    RETURN QUERY SELECT * FROM public.repo_sync_run_result WHERE revision = admitted_revision;
END;
$$;

-- The run's tenant scope is checked before trying to lock GitHub authority.
-- Acquire GitHub/deletion locks before the ref lock, as in admission.
CREATE FUNCTION public.repo_sync_lock_revision(p_revision bigint, p_current boolean) RETURNS boolean
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    run public.repo_sync_runs%ROWTYPE;
    current_revision bigint;
BEGIN
    IF current_setting('transaction_isolation') <> 'read committed' THEN
        RAISE EXCEPTION 'repo.sync run requires READ COMMITTED' USING ERRCODE = '25001';
    END IF;
    SELECT * INTO run FROM public.repo_sync_runs
        WHERE revision = p_revision
            AND project_id = nullif(current_setting('bind.project_id', true), '')::bigint
            AND org_id = nullif(current_setting('bind.org_id', true), '')::uuid;
    IF NOT FOUND THEN RETURN false; END IF;
    IF NOT public.github_lock_repo_sync_target(
        run.project_id, run.org_id, run.installation_id, run.repo_id, run.git_ref, run.deletion_epoch, run.generation
    ) THEN RETURN false; END IF;
    SELECT ref.current_revision INTO current_revision FROM public.repo_sync_refs AS ref
        WHERE (ref.project_id, ref.repo_id, ref.git_ref) = (run.project_id, run.repo_id, run.git_ref) FOR UPDATE;
    RETURN FOUND AND (NOT p_current OR current_revision = p_revision) IS TRUE;
END;
$$;

CREATE FUNCTION public.repo_sync_lock_run(p_revision bigint) RETURNS SETOF public.repo_sync_run_result
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF public.repo_sync_lock_revision(p_revision, true) THEN
        RETURN QUERY SELECT * FROM public.repo_sync_run_result WHERE revision = p_revision;
    END IF;
END;
$$;

CREATE FUNCTION public.repo_sync_read_receipt(p_revision bigint) RETURNS SETOF public.repo_sync_run_result
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF public.repo_sync_lock_revision(p_revision, false) THEN
        RETURN QUERY SELECT * FROM public.repo_sync_run_result WHERE revision = p_revision AND state = 'accepted';
    END IF;
END;
$$;

CREATE FUNCTION public.repo_sync_cancel_run(p_revision bigint) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    resulting_state text;
BEGIN
    IF NOT public.repo_sync_lock_revision(p_revision, true) THEN RETURN false; END IF;
    UPDATE public.repo_sync_runs SET state = 'cancelled' WHERE revision = p_revision AND state = 'active';
    SELECT state INTO resulting_state FROM public.repo_sync_runs WHERE revision = p_revision;
    RETURN resulting_state = 'cancelled';
END;
$$;

-- The publisher supplies the exact file list derived from sealed coverage
-- and the authoritative provider head observed before opening this transaction.
CREATE FUNCTION public.repo_sync_accept_manifest(
    p_revision bigint, p_provider_head public.repo_git_sha, p_inventory text, p_resolution text, p_files bigint[]
) RETURNS SETOF public.repo_sync_run_result
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    run public.repo_sync_runs%ROWTYPE;
BEGIN
    IF NOT public.repo_sync_lock_revision(p_revision, true) THEN
        RAISE EXCEPTION 'repo.sync revision is no longer current' USING ERRCODE = '55000';
    END IF;
    SELECT * INTO STRICT run FROM public.repo_sync_runs WHERE revision = p_revision;
    IF run.state NOT IN ('active', 'accepted') OR run.head_sha IS DISTINCT FROM p_provider_head THEN
        RAISE EXCEPTION 'repo.sync revision or provider head changed' USING ERRCODE = '55000';
    END IF;
    IF p_inventory IS NULL OR p_inventory COLLATE "C" !~ '^[0-9a-f]{64}$'
        OR p_resolution IS NULL OR p_resolution COLLATE "C" !~ '^[0-9a-f]{64}$'
    THEN
        RAISE EXCEPTION 'repo.sync requires inventory and resolution digests' USING ERRCODE = '22023';
    END IF;
    IF NOT EXISTS (SELECT FROM public.repo_snapshots AS snapshot
        WHERE (snapshot.project_id, snapshot.repo_id, snapshot.commit_sha, snapshot.extractor_version) =
            (run.project_id, run.repo_id, run.head_sha, run.extractor_version)
            AND snapshot.file_index_ids = p_files
    ) THEN
        RAISE EXCEPTION 'repo.sync manifest does not match verified coverage' USING ERRCODE = '23514';
    END IF;
    IF run.state = 'active' THEN
        UPDATE public.repo_sync_runs SET state = 'accepted', accepted_sha = p_provider_head,
            inventory_digest = p_inventory, resolution_digest = p_resolution WHERE revision = p_revision;
    ELSIF (run.inventory_digest, run.resolution_digest) IS DISTINCT FROM (p_inventory, p_resolution) THEN
        RAISE EXCEPTION 'repo.sync receipt already has different digests' USING ERRCODE = '23514';
    END IF;
    RETURN QUERY SELECT * FROM public.repo_sync_run_result WHERE revision = p_revision;
END;
$$;

REVOKE ALL ON public.repo_sync_refs, public.repo_sync_observations, public.repo_sync_runs,
    public.repo_sync_run_result FROM PUBLIC, bind_worker;
REVOKE ALL ON FUNCTION
    public.repo_sync_require_origin(jsonb, bigint, uuid, bigint, bigint, text, bigint, text),
    public.repo_sync_lock_revision(bigint, boolean),
    public.repo_sync_reserve_observation(jsonb, bigint, uuid, bigint, bigint, text, bigint, text),
    public.repo_sync_admit_observation(jsonb, bigint, public.repo_git_sha, integer, bigint, uuid, bigint, bigint, text, bigint, text),
    public.repo_sync_lock_run(bigint), public.repo_sync_read_receipt(bigint), public.repo_sync_cancel_run(bigint),
    public.repo_sync_accept_manifest(bigint, public.repo_git_sha, text, text, bigint[])
    FROM PUBLIC, bind_worker;

GRANT EXECUTE ON FUNCTION
    public.repo_sync_reserve_observation(jsonb, bigint, uuid, bigint, bigint, text, bigint, text),
    public.repo_sync_admit_observation(jsonb, bigint, public.repo_git_sha, integer, bigint, uuid, bigint, bigint, text, bigint, text),
    public.repo_sync_lock_run(bigint), public.repo_sync_read_receipt(bigint), public.repo_sync_cancel_run(bigint),
    public.repo_sync_accept_manifest(bigint, public.repo_git_sha, text, text, bigint[])
    TO bind_worker;
