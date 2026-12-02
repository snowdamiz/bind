CREATE DOMAIN public.callsite_uint64 AS numeric
    CHECK (VALUE BETWEEN 0 AND 18446744073709551615 AND scale(VALUE) = 0);

CREATE DOMAIN public.repo_relative_path AS text COLLATE "C"
    CHECK (VALUE <> '' AND strpos(VALUE, chr(92)) = 0
        AND VALUE !~ '(^|/)[.]{1,2}(/|$)|^/|/$|//|^[A-Za-z]:');

CREATE DOMAIN public.repo_git_sha AS text COLLATE "C"
    CHECK (VALUE ~ '^[0-9a-f]{40}$');

CREATE TABLE public.project_repositories (
    project_id bigint NOT NULL REFERENCES public.projects (id) ON DELETE CASCADE,
    repo_id bigint NOT NULL CHECK (repo_id > 0),
    PRIMARY KEY (project_id, repo_id)
);

CREATE TABLE public.repo_file_indexes (
    project_id bigint NOT NULL,
    repo_id bigint NOT NULL,
    id bigint GENERATED ALWAYS AS IDENTITY,
    path public.repo_relative_path NOT NULL,
    blob_sha public.repo_git_sha NOT NULL,
    resolve_hash bytea NOT NULL CHECK (octet_length(resolve_hash) > 0),
    extractor_version integer NOT NULL CHECK (extractor_version > 0),
    language text NOT NULL CHECK (language IN ('ts', 'tsx', 'js', 'jsx', 'swift')),
    PRIMARY KEY (project_id, repo_id, id),
    UNIQUE (project_id, repo_id, path, blob_sha, resolve_hash),
    FOREIGN KEY (project_id, repo_id)
        REFERENCES public.project_repositories (project_id, repo_id) ON DELETE CASCADE
);

CREATE TABLE public.callsites (
    project_id bigint NOT NULL,
    repo_id bigint NOT NULL,
    file_index_id bigint NOT NULL,
    site_id public.callsite_uint64 NOT NULL,
    line integer NOT NULL CHECK (line >= 1),
    end_line integer NOT NULL CHECK (end_line >= line),
    "column" integer NOT NULL CHECK ("column" >= 1),
    symbol text NOT NULL,
    logger text NOT NULL CHECK (logger <> ''),
    sink_chain text[] NOT NULL,
    recognized_by text NOT NULL CHECK (recognized_by IN ('bound', 'named', 'wrapper', 'declared', 'configured')),
    level smallint CHECK (level BETWEEN 0 AND 24),
    kind text NOT NULL CHECK (kind IN ('text', 'object', 'args')),
    skeleton jsonb NOT NULL CHECK (jsonb_typeof(skeleton) = 'array'),
    holes jsonb NOT NULL CHECK (jsonb_typeof(holes) = 'array'),
    payload_keys jsonb NOT NULL CHECK (jsonb_typeof(payload_keys) = 'array'),
    skeleton_hash public.callsite_uint64 NOT NULL,
    completeness text NOT NULL CHECK (completeness IN ('full', 'partial', 'opaque')),
    flags text[] NOT NULL CHECK (flags <@ ARRAY['test_path', 'generated']),
    variant_of public.callsite_uint64,
    PRIMARY KEY (project_id, repo_id, file_index_id, site_id),
    FOREIGN KEY (project_id, repo_id, file_index_id)
        REFERENCES public.repo_file_indexes (project_id, repo_id, id) ON DELETE CASCADE
);

CREATE INDEX callsites_skeleton_lookup
    ON public.callsites (project_id, repo_id, skeleton_hash, file_index_id);

CREATE TABLE public.repo_snapshots (
    project_id bigint NOT NULL,
    repo_id bigint NOT NULL,
    commit_sha public.repo_git_sha NOT NULL,
    extractor_version integer NOT NULL CHECK (extractor_version > 0),
    file_index_ids bigint[] NOT NULL CHECK (
        cardinality(file_index_ids) = 0
        OR (array_ndims(file_index_ids) = 1 AND array_lower(file_index_ids, 1) = 1)
    ),
    PRIMARY KEY (project_id, repo_id, commit_sha, extractor_version),
    FOREIGN KEY (project_id, repo_id)
        REFERENCES public.project_repositories (project_id, repo_id) ON DELETE CASCADE
);

CREATE TABLE public.services (
    project_id bigint NOT NULL REFERENCES public.projects (id) ON DELETE CASCADE,
    service_id text COLLATE "C" NOT NULL CHECK (btrim(service_id) <> ''),
    repo_id bigint,
    include_globs public.repo_relative_path[] NOT NULL CHECK (
        array_ndims(include_globs) = 1 AND cardinality(include_globs) > 0
        AND array_position(include_globs, NULL::public.repo_relative_path) IS NULL
    ),
    exclude_globs public.repo_relative_path[] NOT NULL DEFAULT '{}' CHECK (
        cardinality(exclude_globs) = 0 OR (array_ndims(exclude_globs) = 1
            AND array_position(exclude_globs, NULL::public.repo_relative_path) IS NULL)
    ),
    PRIMARY KEY (project_id, service_id),
    UNIQUE (project_id, service_id, repo_id),
    FOREIGN KEY (project_id, repo_id) REFERENCES public.project_repositories (project_id, repo_id)
);

CREATE INDEX services_repo_lookup ON public.services (project_id, repo_id);

CREATE TABLE public.releases (
    project_id bigint NOT NULL,
    service_id text COLLATE "C" NOT NULL,
    release text COLLATE "C" NOT NULL CHECK (btrim(release) <> ''),
    repo_id bigint,
    commit_sha public.repo_git_sha,
    PRIMARY KEY (project_id, service_id, release),
    FOREIGN KEY (project_id, service_id) REFERENCES public.services (project_id, service_id) ON DELETE CASCADE,
    FOREIGN KEY (project_id, service_id, repo_id) REFERENCES public.services (project_id, service_id, repo_id),
    CHECK ((repo_id IS NULL) = (commit_sha IS NULL))
);

DO $$
DECLARE
    table_name text;
BEGIN
    FOREACH table_name IN ARRAY ARRAY[
        'project_repositories', 'repo_file_indexes', 'callsites', 'repo_snapshots', 'services', 'releases'
    ] LOOP
        EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', table_name);
        EXECUTE format('ALTER TABLE public.%I FORCE ROW LEVEL SECURITY', table_name);
        EXECUTE format('CREATE POLICY project_scope ON public.%I
            USING (project_id = nullif(current_setting(''bind.project_id'', true), '''')::bigint)', table_name);
    END LOOP;
END;
$$;

-- Write a complete file once, including files with zero calls. The supplied
-- resolve hash also covers the extractor version so a new version has a new key.
CREATE FUNCTION public.record_repo_file_index(
    p_project_id bigint, p_repo_id bigint, p_path public.repo_relative_path,
    p_blob_sha public.repo_git_sha, p_resolve_hash bytea, p_extractor_version integer,
    p_language text, p_callsites jsonb
) RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    file_index_id bigint;
    existing_file public.repo_file_indexes%ROWTYPE;
BEGIN
    IF p_project_id IS NULL
        OR p_project_id IS DISTINCT FROM nullif(current_setting('bind.project_id', true), '')::bigint
        OR NOT row_security_active('public.repo_file_indexes'::regclass)
    THEN
        RAISE EXCEPTION 'file indexing requires matching project scope under RLS' USING ERRCODE = '42501';
    END IF;
    IF jsonb_typeof(p_callsites) IS DISTINCT FROM 'array' THEN
        RAISE EXCEPTION 'expected a call-site array' USING ERRCODE = '22023';
    END IF;

    INSERT INTO public.repo_file_indexes (project_id, repo_id, path, blob_sha, resolve_hash, extractor_version, language)
    VALUES (p_project_id, p_repo_id, p_path, p_blob_sha, p_resolve_hash, p_extractor_version, p_language)
    ON CONFLICT (project_id, repo_id, path, blob_sha, resolve_hash) DO NOTHING
    RETURNING id INTO file_index_id;

    IF file_index_id IS NULL THEN
        SELECT f.* INTO STRICT existing_file FROM public.repo_file_indexes AS f
        WHERE (f.project_id, f.repo_id, f.path, f.blob_sha, f.resolve_hash) =
            (p_project_id, p_repo_id, p_path, p_blob_sha, p_resolve_hash)
        FOR KEY SHARE;
        IF (existing_file.extractor_version, existing_file.language) <> (p_extractor_version, p_language) THEN
            RAISE EXCEPTION 'file index key used with different extractor inputs' USING ERRCODE = '23514';
        END IF;
        RETURN existing_file.id;
    END IF;

    INSERT INTO public.callsites (project_id, repo_id, file_index_id, site_id, line, end_line, "column",
        symbol, logger, sink_chain, recognized_by, level, kind, skeleton, holes, payload_keys, skeleton_hash,
        completeness, flags, variant_of)
    SELECT p_project_id, p_repo_id, file_index_id, c.site_id, c.line, c.end_line, c."column",
        c.symbol, c.logger, c.sink_chain, c.recognized_by, c.level, c.kind, c.skeleton, c.holes, c.payload_keys,
        c.skeleton_hash, c.completeness, c.flags, c.variant_of
    FROM jsonb_to_recordset(p_callsites) AS c(site_id public.callsite_uint64, line integer, end_line integer,
        "column" integer, symbol text, logger text, sink_chain text[], recognized_by text, level smallint,
        kind text, skeleton jsonb, holes jsonb, payload_keys jsonb, skeleton_hash public.callsite_uint64,
        completeness text, flags text[], variant_of public.callsite_uint64);
    RETURN file_index_id;
END;
$$;

REVOKE EXECUTE ON FUNCTION public.record_repo_file_index(
    bigint, bigint, public.repo_relative_path, public.repo_git_sha, bytea, integer, text, jsonb) FROM PUBLIC;

-- A manifest is one packed list. Lock its repository link against unlink
-- before resolving the IDs, and admit at most one index per path.
CREATE FUNCTION public.check_repo_snapshot_files() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
BEGIN
    IF NEW.project_id IS DISTINCT FROM nullif(current_setting('bind.project_id', true), '')::bigint
        OR NOT row_security_active('public.repo_file_indexes'::regclass)
    THEN
        RAISE EXCEPTION 'snapshot indexing requires matching project scope under RLS' USING ERRCODE = '42501';
    END IF;
    PERFORM 1 FROM public.project_repositories AS r
        WHERE (r.project_id, r.repo_id) = (NEW.project_id, NEW.repo_id) FOR KEY SHARE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'snapshot requires a linked repository' USING ERRCODE = '23503';
    END IF;
    IF (SELECT count(DISTINCT f.path) FROM unnest(NEW.file_index_ids) AS m(file_index_id)
        JOIN public.repo_file_indexes AS f ON (f.project_id, f.repo_id, f.id, f.extractor_version) =
            (NEW.project_id, NEW.repo_id, m.file_index_id, NEW.extractor_version))
        <> cardinality(NEW.file_index_ids)
    THEN
        RAISE EXCEPTION 'snapshot requires one local file index per path and extractor version' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER repo_snapshots_check_files BEFORE INSERT ON public.repo_snapshots
    FOR EACH ROW EXECUTE FUNCTION public.check_repo_snapshot_files();
REVOKE EXECUTE ON FUNCTION public.check_repo_snapshot_files() FROM PUBLIC;

-- Only unlink can remove a file index. This preserves packed manifest references.
CREATE FUNCTION public.keep_repo_index_immutable() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog
AS $$
BEGIN
    IF TG_OP = 'UPDATE' OR EXISTS (
        SELECT 1 FROM public.project_repositories AS r
        WHERE (r.project_id, r.repo_id) = (OLD.project_id, OLD.repo_id)
    ) THEN
        RAISE EXCEPTION 'repository index is immutable while linked' USING ERRCODE = '23514';
    END IF;
    RETURN OLD;
END;
$$;

CREATE TRIGGER repo_file_indexes_immutable BEFORE UPDATE OR DELETE ON public.repo_file_indexes
    FOR EACH ROW EXECUTE FUNCTION public.keep_repo_index_immutable();
CREATE TRIGGER repo_snapshots_immutable BEFORE UPDATE OR DELETE ON public.repo_snapshots
    FOR EACH ROW EXECUTE FUNCTION public.keep_repo_index_immutable();
REVOKE EXECUTE ON FUNCTION public.keep_repo_index_immutable() FROM PUBLIC;

-- Preserve the exact key as a tombstone, including across service remaps.
CREATE FUNCTION public.retire_exact_release() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog
AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF NEW.repo_id IS NULL OR NEW.commit_sha IS NULL THEN
            RAISE EXCEPTION 'a new release requires its linked repository and commit' USING ERRCODE = '23514';
        END IF;
        RETURN NEW;
    END IF;
    IF (NEW.project_id, NEW.service_id, NEW.release) IS DISTINCT FROM (OLD.project_id, OLD.service_id, OLD.release)
        OR NEW.repo_id IS NOT NULL OR NEW.commit_sha IS NOT NULL
    THEN
        RAISE EXCEPTION 'exact release can only transition to stale' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER releases_retire_exact BEFORE INSERT OR UPDATE ON public.releases
    FOR EACH ROW EXECUTE FUNCTION public.retire_exact_release();
REVOKE EXECUTE ON FUNCTION public.retire_exact_release() FROM PUBLIC;

DO $$
BEGIN
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'bind_api') THEN
        GRANT SELECT ON public.project_repositories, public.services TO bind_api;
        GRANT INSERT, UPDATE (include_globs, exclude_globs) ON public.services TO bind_api;
    END IF;
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'bind_worker') THEN
        GRANT SELECT ON public.project_repositories, public.repo_file_indexes, public.callsites,
            public.repo_snapshots, public.services, public.releases TO bind_worker;
        GRANT DELETE ON public.project_repositories TO bind_worker;
        GRANT INSERT ON public.repo_snapshots, public.services, public.releases TO bind_worker;
        GRANT UPDATE (repo_id, include_globs, exclude_globs) ON public.services TO bind_worker;
        GRANT UPDATE (repo_id, commit_sha) ON public.releases TO bind_worker;
        GRANT EXECUTE ON FUNCTION public.record_repo_file_index(
            bigint, bigint, public.repo_relative_path, public.repo_git_sha, bytea, integer, text, jsonb) TO bind_worker;
    END IF;
END;
$$;
