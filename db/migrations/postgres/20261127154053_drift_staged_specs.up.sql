CREATE TABLE public.drift_staged_specs (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    project_id bigint NOT NULL,
    repo_id bigint NOT NULL,
    pull_number bigint NOT NULL,
    report_id bigint NOT NULL,
    service_id text COLLATE "C" NOT NULL,
    file_index_id bigint NOT NULL,
    site_id public.callsite_uint64 NOT NULL,
    skeleton_hash public.callsite_uint64 NOT NULL,
    draft_source text COLLATE "C" NOT NULL CHECK (octet_length(draft_source) BETWEEN 1 AND 65536),
    FOREIGN KEY (project_id, repo_id, pull_number, report_id)
        REFERENCES public.drift_reports ON DELETE CASCADE,
    FOREIGN KEY (project_id, repo_id, file_index_id, site_id)
        REFERENCES public.callsites ON DELETE CASCADE
);

CREATE INDEX drift_staged_specs_lookup
    ON public.drift_staged_specs (project_id, repo_id, service_id, skeleton_hash);
CREATE INDEX drift_staged_specs_report
    ON public.drift_staged_specs (project_id, repo_id, pull_number, report_id);
CREATE INDEX drift_staged_specs_site
    ON public.drift_staged_specs (project_id, repo_id, file_index_id, site_id);

CREATE TABLE public.drift_staged_spec_closures (
    project_id bigint NOT NULL,
    repo_id bigint NOT NULL,
    pull_number bigint NOT NULL,
    report_id bigint NOT NULL,
    closed_at_unix bigint NOT NULL CHECK (closed_at_unix > 0),
    PRIMARY KEY (project_id, repo_id, pull_number, report_id),
    FOREIGN KEY (project_id, repo_id, pull_number, report_id)
        REFERENCES public.drift_reports ON DELETE CASCADE
);

ALTER TABLE public.drift_staged_specs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.drift_staged_specs FORCE ROW LEVEL SECURITY;
CREATE POLICY project_scope ON public.drift_staged_specs
    USING (project_id = (SELECT public.event_visibility_project()));
ALTER TABLE public.drift_staged_spec_closures ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.drift_staged_spec_closures FORCE ROW LEVEL SECURITY;
CREATE POLICY project_scope ON public.drift_staged_spec_closures
    USING (project_id = (SELECT public.event_visibility_project()));

-- Match the report journal -> repository lock order. Serialize staging,
-- report changes, and closure per repository through each short transaction.
CREATE FUNCTION public.drift_staged_repo(p_project bigint, p_repo bigint, p_epoch bigint)
RETURNS boolean LANGUAGE plpgsql VOLATILE SET search_path = pg_catalog
AS $$
BEGIN
    IF current_setting('transaction_isolation') <> 'read committed' THEN
        RAISE EXCEPTION 'staged parser authority requires READ COMMITTED' USING ERRCODE = '25001';
    END IF;
    IF NOT EXISTS (
        SELECT FROM public.field_stats_lock_deletion_snapshot(p_project) AS journal
        WHERE journal.decision = 'exclude_records' AND journal.epoch = p_epoch
    ) THEN
        RETURN false;
    END IF;
    PERFORM FROM public.project_repositories AS repo
    WHERE (repo.project_id, repo.repo_id) = (p_project, p_repo) FOR UPDATE;
    RETURN FOUND;
END;
$$;

CREATE FUNCTION public.drift_staged_scope(p_project bigint, p_repo bigint, p_epoch bigint, p_service text)
RETURNS TABLE (mapping jsonb)
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = pg_catalog
AS $$
BEGIN
    IF NOT public.drift_staged_repo(p_project, p_repo, p_epoch) THEN
        RETURN;
    END IF;
    RETURN QUERY
    SELECT jsonb_build_object('include', service.include_globs, 'exclude', service.exclude_globs)
    FROM public.services AS service
    WHERE (service.project_id, service.repo_id, service.service_id) = (p_project, p_repo, p_service)
      AND cardinality(service.include_globs) + cardinality(service.exclude_globs) <= 512
      AND octet_length(service.include_globs::text) + octet_length(service.exclude_globs::text) <= 65536
    FOR SHARE;
END;
$$;

CREATE FUNCTION public.drift_staged_index_site(
    p_project bigint, p_repo bigint, p_commit public.repo_git_sha, p_extractor integer,
    p_path public.repo_relative_path, p_blob public.repo_git_sha,
    p_site public.callsite_uint64, p_hash public.callsite_uint64
) RETURNS SETOF public.callsites LANGUAGE sql STABLE SET search_path = pg_catalog
AS $$
    SELECT site.*
    FROM public.repo_snapshots AS manifest
    JOIN public.repo_file_indexes AS file
      ON (file.project_id, file.repo_id, file.extractor_version) =
         (manifest.project_id, manifest.repo_id, manifest.extractor_version)
      AND file.id = ANY(manifest.file_index_ids)
    JOIN public.callsites AS site
      ON (site.project_id, site.repo_id, site.file_index_id) = (file.project_id, file.repo_id, file.id)
    WHERE (manifest.project_id, manifest.repo_id, manifest.commit_sha, manifest.extractor_version) =
          (p_project, p_repo, p_commit, p_extractor)
      AND (file.path, file.blob_sha, site.site_id, site.skeleton_hash) = (p_path, p_blob, p_site, p_hash)
      AND site.completeness = 'full'
$$;

CREATE FUNCTION public.drift_staged_current_reports(p_project bigint, p_repo bigint, p_epoch bigint)
RETURNS SETOF public.drift_reports LANGUAGE sql STABLE SET search_path = pg_catalog
AS $$
    SELECT report.*
    FROM public.drift_report_pulls AS pull
    JOIN public.drift_reports AS report
      ON (report.project_id, report.repo_id, report.pull_number, report.id) =
         (pull.project_id, pull.repo_id, pull.pull_number, pull.published_report_id)
    WHERE (pull.project_id, pull.repo_id, pull.deletion_epoch) = (p_project, p_repo, p_epoch)
      AND (report.head_sha, report.base_sha, report.deletion_epoch) =
          (pull.head_sha, pull.base_sha, pull.deletion_epoch)
$$;

CREATE FUNCTION public.drift_staged_expired(p_project bigint, p_repo bigint, p_pull bigint, p_report bigint)
RETURNS boolean LANGUAGE sql STABLE SET search_path = pg_catalog
AS $$
    SELECT EXISTS (
        SELECT FROM public.drift_staged_spec_closures AS closure
        WHERE (closure.project_id, closure.repo_id, closure.pull_number, closure.report_id) =
              (p_project, p_repo, p_pull, p_report)
          AND closure.closed_at_unix + 1209600 <= extract(epoch FROM statement_timestamp())
    )
$$;

-- Compare runs of literal text between holes. Hole names/classes belong to
-- the parser draft, while the indexed skeleton carries numbered references.
CREATE FUNCTION public.drift_staged_literal_parts(segments jsonb)
RETURNS text[] LANGUAGE sql IMMUTABLE STRICT SET search_path = pg_catalog
AS $$
    WITH parts AS (
        SELECT ord, segment ->> 'lit' AS literal,
               count(*) FILTER (WHERE segment ? 'hole') OVER (ORDER BY ord) AS part
        FROM jsonb_array_elements(segments) WITH ORDINALITY AS input(segment, ord)
    )
    SELECT ARRAY[coalesce(max(literal) FILTER (WHERE part = 0), '')]
           || coalesce(array_agg(literal ORDER BY part) FILTER (WHERE part > 0), '{}')
    FROM (
        SELECT part, coalesce(string_agg(literal, '' ORDER BY ord), '') AS literal
        FROM parts GROUP BY part
    ) AS runs
$$;

CREATE FUNCTION public.drift_staged_matches(
    p_match jsonb, p_site public.callsites
) RETURNS boolean LANGUAGE sql IMMUTABLE SET search_path = pg_catalog
AS $$
    SELECT p_match ->> 'kind' = p_site.kind
        AND CASE p_site.kind
        WHEN 'text' THEN has_literal
            AND parts = public.drift_staged_literal_parts(p_match -> 'segments')
        WHEN 'args' THEN has_literal
            AND parts = ARRAY(SELECT jsonb_array_elements_text(p_match -> 'strings'))
        WHEN 'object' THEN
            (has_literal OR jsonb_array_length(p_site.payload_keys) > 0)
            AND ARRAY(
                SELECT DISTINCT key COLLATE "C" FROM jsonb_array_elements_text(p_match -> 'shape') AS key
                WHERE key IS DISTINCT FROM p_match #>> '{message,path}' ORDER BY 1
            ) = ARRAY(
                SELECT DISTINCT (key ->> 'key') COLLATE "C" FROM jsonb_array_elements(p_site.payload_keys) AS key
                WHERE (key ->> 'key') IS DISTINCT FROM p_match #>> '{message,path}' ORDER BY 1
            )
            AND CASE WHEN p_match ? 'message' THEN
                parts = public.drift_staged_literal_parts(p_match #> '{message,segments}')
            ELSE parts = ARRAY[''] END
        ELSE false END
    FROM (SELECT public.drift_staged_literal_parts(p_site.skeleton) AS parts) AS indexed
    CROSS JOIN LATERAL (SELECT EXISTS (SELECT FROM unnest(parts) AS part WHERE part <> '') AS has_literal) AS literals
$$;

CREATE FUNCTION public.drift_stage_spec(
    p_project bigint, p_repo bigint, p_epoch bigint, p_service text,
    p_pull bigint, p_report bigint, p_head public.repo_git_sha, p_base public.repo_git_sha,
    p_extractor integer, p_path public.repo_relative_path, p_blob public.repo_git_sha,
    p_site public.callsite_uint64, p_hash public.callsite_uint64, p_raw text
) RETURNS TABLE (outcome text, receipt_id bigint)
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    indexed public.callsites%ROWTYPE;
    draft jsonb;
    prior bigint;
BEGIN
    IF NOT EXISTS (SELECT FROM public.drift_staged_scope(p_project, p_repo, p_epoch, p_service))
        OR NOT EXISTS (
            SELECT FROM public.drift_staged_current_reports(p_project, p_repo, p_epoch) AS report
            WHERE (report.pull_number, report.id, report.head_sha, report.base_sha) =
                  (p_pull, p_report, p_head, p_base)
              AND EXISTS (
                  SELECT FROM jsonb_array_elements(report.findings) AS facts(finding)
                  WHERE finding ->> 'head_site_id' = p_site::text
                    AND finding ->> 'kind' IN ('callsite_added', 'reworded', 'field_added',
                        'field_changed', 'field_removed', 'severity_changed', 'pii_added')
              )
        )
    THEN
        RETURN QUERY SELECT 'unavailable'::text, NULL::bigint;
        RETURN;
    END IF;

    SELECT * INTO indexed FROM public.drift_staged_index_site(p_project, p_repo, p_head, p_extractor,
        p_path, p_blob, p_site, p_hash);
    IF NOT FOUND THEN
        RETURN QUERY SELECT 'unavailable'::text, NULL::bigint;
        RETURN;
    END IF;
    IF p_raw IS NULL OR octet_length(p_raw) NOT BETWEEN 1 AND 65536 THEN
        RAISE EXCEPTION 'invalid staged parser draft size' USING ERRCODE = '22023';
    END IF;
    draft := p_raw::jsonb;
    IF (draft ->> 'origin' = 'agent'
        AND draft #>> '{source,kind}' = 'callsite'
        AND NOT ((draft -> 'source') ? 'valid_from_commit')
        AND (draft #>> '{source,path}') COLLATE "C" = p_path
        AND draft #>> '{source,line}' = indexed.line::text
        AND (draft #>> '{source,symbol}' IS NULL OR (draft #>> '{source,symbol}') COLLATE "C" = indexed.symbol COLLATE "C")
        AND (draft #>> '{source,logger}' IS NULL OR (draft #>> '{source,logger}') COLLATE "C" = indexed.logger COLLATE "C")
        AND public.drift_staged_matches(draft -> 'match', indexed)) IS NOT TRUE
    THEN
        RETURN QUERY SELECT 'draft_mismatch'::text, NULL::bigint;
        RETURN;
    END IF;

    SELECT spec.id INTO prior FROM public.drift_staged_specs AS spec
    WHERE (spec.project_id, spec.repo_id, spec.pull_number, spec.report_id, spec.service_id,
           spec.file_index_id, spec.site_id) =
          (p_project, p_repo, p_pull, p_report, p_service, indexed.file_index_id, p_site)
      AND spec.draft_source = p_raw COLLATE "C";
    IF FOUND THEN
        RETURN QUERY SELECT 'replayed'::text, prior;
    ELSIF EXISTS (
        SELECT FROM public.drift_staged_spec_closures AS closure
        WHERE (closure.project_id, closure.repo_id, closure.pull_number, closure.report_id) =
              (p_project, p_repo, p_pull, p_report)
    ) THEN
        RETURN QUERY SELECT 'unavailable'::text, NULL::bigint;
    ELSIF (SELECT count(*) FROM public.drift_staged_specs AS spec
        WHERE (spec.project_id, spec.repo_id, spec.pull_number, spec.report_id, spec.service_id,
               spec.file_index_id, spec.site_id) =
              (p_project, p_repo, p_pull, p_report, p_service, indexed.file_index_id, p_site)) >= 2 THEN
        RETURN QUERY SELECT 'competing'::text, NULL::bigint;
    ELSE
        INSERT INTO public.drift_staged_specs
            (project_id, repo_id, pull_number, report_id, service_id, file_index_id, site_id, skeleton_hash, draft_source)
        VALUES (p_project, p_repo, p_pull, p_report, p_service, indexed.file_index_id, p_site, p_hash, p_raw)
        RETURNING id INTO prior;
        RETURN QUERY SELECT 'stored'::text, prior;
    END IF;
END;
$$;

CREATE FUNCTION public.drift_staged_landing(
    p_project bigint, p_repo bigint, p_epoch bigint, p_service text,
    p_landed public.repo_git_sha, p_extractor integer, p_path public.repo_relative_path,
    p_blob public.repo_git_sha, p_site public.callsite_uint64, p_hash public.callsite_uint64
) RETURNS TABLE (outcome text, basis jsonb, draft_source text, other_paths jsonb)
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    landed public.callsites%ROWTYPE;
    candidates bigint[];
    collisions jsonb;
BEGIN
    IF NOT EXISTS (SELECT FROM public.drift_staged_scope(p_project, p_repo, p_epoch, p_service)) THEN
        RETURN QUERY SELECT 'unavailable'::text, NULL::jsonb, NULL::text, NULL::jsonb;
        RETURN;
    END IF;
    SELECT * INTO landed FROM public.drift_staged_index_site(p_project, p_repo, p_landed, p_extractor,
        p_path, p_blob, p_site, p_hash);
    IF NOT FOUND THEN
        RETURN QUERY SELECT 'unavailable'::text, NULL::jsonb, NULL::text, NULL::jsonb;
        RETURN;
    END IF;

    candidates := ARRAY(
        SELECT spec.id FROM public.drift_staged_specs AS spec
        JOIN public.drift_staged_current_reports(p_project, p_repo, p_epoch) AS report
          ON (report.pull_number, report.id) = (spec.pull_number, spec.report_id)
        WHERE (spec.project_id, spec.repo_id, spec.service_id, spec.skeleton_hash) =
              (p_project, p_repo, p_service, p_hash)
          AND NOT public.drift_staged_expired(p_project, p_repo, spec.pull_number, spec.report_id)
        LIMIT 2
    );
    IF cardinality(candidates) <> 1 THEN
        RETURN QUERY SELECT CASE WHEN cardinality(candidates) = 0 THEN 'unavailable' ELSE 'ambiguous' END,
            NULL::jsonb, NULL::text, NULL::jsonb;
        RETURN;
    END IF;

    SELECT coalesce(jsonb_agg(path), '[]'::jsonb) INTO collisions
    FROM (
        SELECT file.path FROM public.repo_snapshots AS manifest
        JOIN public.callsites AS site
          ON (site.project_id, site.repo_id, site.skeleton_hash) = (manifest.project_id, manifest.repo_id, p_hash)
          AND site.file_index_id = ANY(manifest.file_index_ids)
        JOIN public.repo_file_indexes AS file
          ON (file.project_id, file.repo_id, file.id) = (site.project_id, site.repo_id, site.file_index_id)
        WHERE (manifest.project_id, manifest.repo_id, manifest.commit_sha, manifest.extractor_version) =
              (p_project, p_repo, p_landed, p_extractor)
          AND (site.file_index_id, site.site_id) <> (landed.file_index_id, landed.site_id)
        LIMIT 129
    ) AS other_sites;

    RETURN QUERY
    SELECT 'found'::text, jsonb_build_object(
        'receipt', spec.id::text, 'pull', spec.pull_number::text, 'report', spec.report_id::text,
        'head', report.head_sha, 'base', report.base_sha, 'head_blob', file.blob_sha,
        'head_site', head.site_id::text, 'line', landed.line, 'symbol', landed.symbol, 'logger', landed.logger
    ), spec.draft_source, collisions
    FROM public.drift_staged_specs AS spec
    JOIN public.drift_reports AS report
      ON (report.project_id, report.repo_id, report.pull_number, report.id) =
         (spec.project_id, spec.repo_id, spec.pull_number, spec.report_id)
    JOIN public.callsites AS head
      ON (head.project_id, head.repo_id, head.file_index_id, head.site_id) =
         (spec.project_id, spec.repo_id, spec.file_index_id, spec.site_id)
    JOIN public.repo_file_indexes AS file
      ON (file.project_id, file.repo_id, file.id) = (head.project_id, head.repo_id, head.file_index_id)
    WHERE spec.id = candidates[1] AND file.path = p_path AND file.extractor_version = p_extractor
      AND head.completeness = 'full'
      AND (head.kind, head.skeleton, head.holes, head.payload_keys, head.symbol, head.logger) =
          (landed.kind, landed.skeleton, landed.holes, landed.payload_keys, landed.symbol, landed.logger);
    IF NOT FOUND THEN
        RETURN QUERY SELECT 'unavailable'::text, NULL::jsonb, NULL::text, NULL::jsonb;
    END IF;
END;
$$;

CREATE FUNCTION public.drift_staged_close(
    p_project bigint, p_repo bigint, p_epoch bigint, p_pull bigint, p_report bigint,
    p_head public.repo_git_sha, p_base public.repo_git_sha, p_closed bigint
) RETURNS text LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = pg_catalog
AS $$
BEGIN
    IF p_closed IS NULL OR p_closed <= 0 OR p_closed > extract(epoch FROM clock_timestamp()) THEN
        RAISE EXCEPTION 'invalid closed-unmerged timestamp' USING ERRCODE = '22023';
    END IF;
    IF NOT public.drift_staged_repo(p_project, p_repo, p_epoch) OR NOT EXISTS (
        SELECT FROM public.drift_staged_current_reports(p_project, p_repo, p_epoch) AS report
        WHERE (report.pull_number, report.id, report.head_sha, report.base_sha) = (p_pull, p_report, p_head, p_base)
    ) THEN
        RETURN 'unavailable';
    END IF;

    INSERT INTO public.drift_staged_spec_closures
        (project_id, repo_id, pull_number, report_id, closed_at_unix)
    VALUES (p_project, p_repo, p_pull, p_report, p_closed)
    ON CONFLICT DO NOTHING;
    IF FOUND THEN
        RETURN 'recorded';
    END IF;
    RETURN (
        SELECT CASE WHEN closed_at_unix = p_closed THEN 'replayed' ELSE 'conflict' END
        FROM public.drift_staged_spec_closures
        WHERE (project_id, repo_id, pull_number, report_id) = (p_project, p_repo, p_pull, p_report)
    );
END;
$$;

REVOKE ALL ON public.drift_staged_specs, public.drift_staged_spec_closures FROM PUBLIC;
REVOKE ALL ON FUNCTION
    public.drift_staged_repo(bigint, bigint, bigint),
    public.drift_staged_index_site(bigint, bigint, public.repo_git_sha, integer, public.repo_relative_path,
        public.repo_git_sha, public.callsite_uint64, public.callsite_uint64),
    public.drift_staged_current_reports(bigint, bigint, bigint),
    public.drift_staged_expired(bigint, bigint, bigint, bigint),
    public.drift_staged_literal_parts(jsonb),
    public.drift_staged_matches(jsonb, public.callsites),
    public.drift_staged_scope(bigint, bigint, bigint, text),
    public.drift_stage_spec(bigint, bigint, bigint, text, bigint, bigint, public.repo_git_sha, public.repo_git_sha,
        integer, public.repo_relative_path, public.repo_git_sha, public.callsite_uint64, public.callsite_uint64, text),
    public.drift_staged_landing(bigint, bigint, bigint, text, public.repo_git_sha, integer, public.repo_relative_path,
        public.repo_git_sha, public.callsite_uint64, public.callsite_uint64),
    public.drift_staged_close(bigint, bigint, bigint, bigint, bigint, public.repo_git_sha, public.repo_git_sha, bigint)
FROM PUBLIC;
GRANT EXECUTE ON FUNCTION
    public.drift_staged_scope(bigint, bigint, bigint, text),
    public.drift_stage_spec(bigint, bigint, bigint, text, bigint, bigint, public.repo_git_sha, public.repo_git_sha,
        integer, public.repo_relative_path, public.repo_git_sha, public.callsite_uint64, public.callsite_uint64, text),
    public.drift_staged_landing(bigint, bigint, bigint, text, public.repo_git_sha, integer, public.repo_relative_path,
        public.repo_git_sha, public.callsite_uint64, public.callsite_uint64),
    public.drift_staged_close(bigint, bigint, bigint, bigint, bigint, public.repo_git_sha, public.repo_git_sha, bigint)
TO bind_worker;
