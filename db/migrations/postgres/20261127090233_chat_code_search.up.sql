-- The verified repository publisher supplies the GitHub names for this numeric
-- repository and selects its default-branch manifest after publishing facts.
CREATE TABLE public.chat_code_repo_heads (
    project_id bigint NOT NULL,
    repo_id bigint NOT NULL,
    commit_sha public.repo_git_sha NOT NULL
        CHECK (commit_sha <> repeat('0', 40)),
    extractor_version integer NOT NULL,
    owner_name text NOT NULL CHECK (owner_name COLLATE "C" ~ '^[A-Za-z0-9][A-Za-z0-9-]{0,38}$'),
    repo_name text NOT NULL CHECK (repo_name COLLATE "C" ~ '^[A-Za-z0-9_.-]{1,100}$'
        AND repo_name NOT IN ('.', '..')),
    published_ns bigint NOT NULL DEFAULT (extract(epoch FROM clock_timestamp()) * 1000000000)::bigint,
    PRIMARY KEY (project_id, repo_id, published_ns),
    FOREIGN KEY (project_id, repo_id, commit_sha, extractor_version)
        REFERENCES public.repo_snapshots (project_id, repo_id, commit_sha, extractor_version) ON DELETE CASCADE
);

CREATE TABLE public.chat_code_names (
    project_id bigint NOT NULL,
    repo_id bigint NOT NULL,
    file_index_id bigint NOT NULL,
    kind text NOT NULL CHECK (kind IN ('import', 'callee')),
    name text COLLATE "C" NOT NULL CHECK (octet_length(name) BETWEEN 1 AND 2048),
    line integer NOT NULL CHECK (line > 0),
    "column" integer NOT NULL CHECK ("column" > 0),
    published_ns bigint NOT NULL DEFAULT (extract(epoch FROM clock_timestamp()) * 1000000000)::bigint,
    PRIMARY KEY (project_id, kind, name, repo_id, file_index_id, line, "column"),
    FOREIGN KEY (project_id, repo_id, file_index_id)
        REFERENCES public.repo_file_indexes (project_id, repo_id, id) ON DELETE CASCADE
);

CREATE TABLE public.chat_code_template_sites (
    project_id bigint NOT NULL,
    template_id text NOT NULL,
    repo_id bigint NOT NULL,
    file_index_id bigint NOT NULL,
    site_id public.callsite_uint64 NOT NULL,
    published_ns bigint NOT NULL DEFAULT (extract(epoch FROM clock_timestamp()) * 1000000000)::bigint,
    PRIMARY KEY (project_id, template_id, repo_id, file_index_id, site_id),
    FOREIGN KEY (project_id, template_id)
        REFERENCES public.registry_templates (project_id, id) ON DELETE CASCADE,
    FOREIGN KEY (project_id, repo_id, file_index_id, site_id)
        REFERENCES public.callsites (project_id, repo_id, file_index_id, site_id) ON DELETE CASCADE
);

DO $$
DECLARE
    relation text;
BEGIN
    FOREACH relation IN ARRAY ARRAY['chat_code_repo_heads', 'chat_code_names', 'chat_code_template_sites'] LOOP
        EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', relation);
        EXECUTE format('ALTER TABLE public.%I FORCE ROW LEVEL SECURITY', relation);
        EXECUTE format('CREATE POLICY project_scope ON public.%I
            USING (project_id = nullif(current_setting(''bind.project_id'', true), '''')::bigint)', relation);
    END LOOP;
END;
$$;

-- Each cell says whether the glob prefix matched that many path segments.
-- A globstar can match zero segments or extend its previous match by one.
CREATE FUNCTION public.chat_code_path_matches(path text, glob text) RETURNS boolean
LANGUAGE plpgsql IMMUTABLE STRICT SET search_path = pg_catalog
AS $$
DECLARE
    parts text[] := string_to_array(path, '/');
    size integer := cardinality(parts);
    part text;
    pattern text;
    previous boolean[] := array_fill(false, ARRAY[size + 1], ARRAY[0]);
    matched boolean[];
BEGIN
    IF glob = '' OR glob = '**' OR glob = path THEN
        RETURN true;
    END IF;
    IF strpos(glob, '*') = 0 AND strpos(glob, '?') = 0 THEN
        RETURN false;
    END IF;
    previous[0] := true;
    FOREACH part IN ARRAY string_to_array(glob, '/') LOOP
        matched := array_fill(false, ARRAY[size + 1], ARRAY[0]);
        IF part = '**' THEN
            matched[0] := previous[0];
            FOR i IN 1..size LOOP
                matched[i] := previous[i] OR matched[i - 1];
            END LOOP;
        ELSE
            pattern := replace(replace(replace(replace(replace(part,
                chr(92), chr(92) || chr(92)), '%', chr(92) || '%'), '_', chr(92) || '_'), '*', '%'), '?', '_');
            FOR i IN 1..size LOOP
                matched[i] := previous[i - 1] AND parts[i] COLLATE "C" LIKE pattern ESCAPE chr(92);
            END LOOP;
        END IF;
        previous := matched;
    END LOOP;
    RETURN previous[size];
END;
$$;

CREATE FUNCTION public.chat_search_code(
    p_project bigint, p_cutoff_ns bigint, p_kind text, p_query text, p_glob text
) RETURNS TABLE (
    path text, line integer, preview text, commit_sha text, owner_name text, repo_name text
)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog SET row_security = on
AS $$
    WITH heads AS (
        SELECT DISTINCT ON (head.repo_id) head.*
        FROM public.chat_code_repo_heads head
        WHERE head.project_id = p_project AND head.published_ns <= p_cutoff_ns
          AND head.project_id = nullif(current_setting('bind.project_id', true), '')::bigint
          AND row_security_active('public.chat_code_repo_heads'::regclass)
          AND octet_length(p_query) BETWEEN 1 AND 2048 AND octet_length(p_glob) <= 2048
        ORDER BY head.repo_id, head.published_ns DESC
    ), files AS (
        SELECT file.project_id, file.repo_id, file.id, file.path,
               head.commit_sha, head.owner_name, head.repo_name
        FROM heads head
        JOIN public.repo_snapshots snapshot USING (project_id, repo_id, commit_sha, extractor_version)
        CROSS JOIN LATERAL unnest(snapshot.file_index_ids) manifest(file_id)
        JOIN public.repo_file_indexes file
            ON (file.project_id, file.repo_id, file.id) = (head.project_id, head.repo_id, manifest.file_id)
        WHERE octet_length(file.path) <= 4096 AND public.chat_code_path_matches(file.path, p_glob)
    ), event_sites AS (
        SELECT DISTINCT fact.project_id, fact.repo_id, fact.file_index_id, fact.site_id
        FROM public.chat_code_template_sites fact
        JOIN public.registry_templates template ON (template.project_id, template.id) = (fact.project_id, fact.template_id)
        LEFT JOIN public.registry_event_types event
            ON (event.project_id, event.id) = (template.project_id, template.event_type_id)
        WHERE p_kind = 'event' AND fact.project_id = p_project AND fact.published_ns <= p_cutoff_ns
          AND (template.id = p_query OR
            ((event.id = p_query OR event.name = p_query) AND EXISTS (
                SELECT FROM public.registry_parser_specs spec
                WHERE (spec.project_id, spec.template_id, spec.event_type_id) = (fact.project_id, template.id, event.id)
                  AND extract(epoch FROM spec.published_at) * 1000000000 <= p_cutoff_ns
            )))
    ), hits AS (
        SELECT file.*, site.line, site."column", site.site_id AS ordinal,
               site.symbol, site.skeleton
        FROM files file
        JOIN public.callsites site ON (site.project_id, site.repo_id, site.file_index_id) = (file.project_id, file.repo_id, file.id)
        WHERE CASE p_kind
            WHEN 'symbol' THEN site.symbol COLLATE "C" = p_query
            WHEN 'text' THEN EXISTS (
                SELECT FROM jsonb_array_elements(site.skeleton) part
                WHERE jsonb_typeof(part -> 'lit') = 'string'
                  AND strpos(lower(part ->> 'lit'), lower(p_query)) > 0
            ) OR EXISTS (
                SELECT FROM jsonb_array_elements(site.holes) hole
                WHERE jsonb_typeof(hole -> 'expr') = 'string'
                  AND strpos(lower(hole ->> 'expr'), lower(p_query)) > 0
            )
            ELSE false
        END
        UNION ALL
        SELECT file.*, site.line, site."column", site.site_id, site.symbol, site.skeleton
        FROM event_sites fact
        JOIN files file ON (file.project_id, file.repo_id, file.id) = (fact.project_id, fact.repo_id, fact.file_index_id)
        JOIN public.callsites site ON (site.project_id, site.repo_id, site.file_index_id, site.site_id) =
                                     (fact.project_id, fact.repo_id, fact.file_index_id, fact.site_id)
        UNION ALL
        SELECT file.*, fact.line, fact."column", NULL, fact.name, NULL
        FROM public.chat_code_names fact
        JOIN files file ON (file.project_id, file.repo_id, file.id) = (fact.project_id, fact.repo_id, fact.file_index_id)
        WHERE fact.project_id = p_project AND fact.published_ns <= p_cutoff_ns
          AND fact.kind = CASE p_kind WHEN 'symbol' THEN 'import' WHEN 'callers' THEN 'callee' END
          AND fact.name = p_query
    ), bounded AS (
        SELECT * FROM hits
        ORDER BY repo_id, path COLLATE "C", line, "column", ordinal, symbol COLLATE "C"
        LIMIT 20
    )
    SELECT hit.path, hit.line,
        regexp_replace(left(coalesce(nullif(message.text, ''), nullif(hit.symbol, ''), 'Indexed call site'), 240),
            '[[:cntrl:]' || chr(133) || chr(8232) || chr(8233) || ']', ' ', 'g'),
        hit.commit_sha, hit.owner_name, hit.repo_name
    FROM bounded hit
    LEFT JOIN LATERAL (
        SELECT string_agg(CASE WHEN jsonb_typeof(part -> 'lit') = 'string'
                   THEN left(part ->> 'lit', 240) ELSE '{…}' END, '' ORDER BY position) AS text
        FROM jsonb_array_elements(hit.skeleton) WITH ORDINALITY AS parts(part, position)
        WHERE position <= 240
    ) message ON true
    ORDER BY hit.repo_id, hit.path COLLATE "C", hit.line, hit."column", hit.ordinal, hit.symbol COLLATE "C"
$$;

REVOKE ALL ON FUNCTION public.chat_code_path_matches(text, text),
    public.chat_search_code(bigint, bigint, text, text, text) FROM PUBLIC;

DO $$
BEGIN
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'bind_api') THEN
        GRANT EXECUTE ON FUNCTION public.chat_search_code(bigint, bigint, text, text, text) TO bind_api;
    END IF;
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'bind_worker') THEN
        GRANT SELECT, INSERT (project_id, repo_id, commit_sha, extractor_version, owner_name, repo_name)
            ON public.chat_code_repo_heads TO bind_worker;
        GRANT SELECT, INSERT (project_id, repo_id, file_index_id, kind, name, line, "column")
            ON public.chat_code_names TO bind_worker;
        GRANT SELECT, INSERT (project_id, template_id, repo_id, file_index_id, site_id)
            ON public.chat_code_template_sites TO bind_worker;
    END IF;
END;
$$;
