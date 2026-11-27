-- Adopt the same tables if the standalone indexer schema was applied earlier.
CREATE TABLE IF NOT EXISTS public.index_blob_facts (
    project_id bigint NOT NULL,
    repo_id bigint NOT NULL,
    blob_sha public.repo_git_sha NOT NULL,
    extractor_version integer NOT NULL CHECK (extractor_version > 0),
    language text NOT NULL CHECK (language IN ('ts', 'tsx', 'js', 'jsx', 'swift')),
    status text NOT NULL CHECK (status IN ('facts', 'excluded', 'poison')),
    facts jsonb,
    CHECK ((status = 'facts' AND jsonb_typeof(facts) = 'object' AND facts IS NOT NULL)
        OR (status <> 'facts' AND facts IS NULL)),
    PRIMARY KEY (project_id, repo_id, blob_sha, extractor_version, language),
    FOREIGN KEY (project_id, repo_id)
        REFERENCES public.project_repositories (project_id, repo_id) ON DELETE CASCADE
);

-- A marker commits before the native call. A release records a confirmed
-- launch/transport failure without counting it as a grammar crash.
CREATE TABLE IF NOT EXISTS public.index_blob_parse_events (
    project_id bigint NOT NULL,
    repo_id bigint NOT NULL,
    blob_sha public.repo_git_sha NOT NULL,
    extractor_version integer NOT NULL CHECK (extractor_version > 0),
    language text NOT NULL CHECK (language IN ('ts', 'tsx', 'js', 'jsx', 'swift')),
    commit_sha public.repo_git_sha NOT NULL,
    run_id text NOT NULL,
    attempt integer NOT NULL CHECK (attempt > 0),
    event text NOT NULL CHECK (event IN ('started', 'released')),
    PRIMARY KEY (project_id, repo_id, blob_sha, extractor_version, language, run_id, attempt, event),
    FOREIGN KEY (project_id, repo_id)
        REFERENCES public.project_repositories (project_id, repo_id) ON DELETE CASCADE
);

ALTER TABLE public.index_blob_facts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.index_blob_facts FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS project_scope ON public.index_blob_facts;
CREATE POLICY project_scope ON public.index_blob_facts
    USING (project_id = nullif(current_setting('bind.project_id', true), '')::bigint);

ALTER TABLE public.index_blob_parse_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.index_blob_parse_events FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS project_scope ON public.index_blob_parse_events;
CREATE POLICY project_scope ON public.index_blob_parse_events
    USING (project_id = nullif(current_setting('bind.project_id', true), '')::bigint);

GRANT SELECT, INSERT ON public.index_blob_facts, public.index_blob_parse_events TO bind_worker;
