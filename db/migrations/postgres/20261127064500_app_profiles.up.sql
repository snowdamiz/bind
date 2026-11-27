CREATE FUNCTION public.valid_app_profile(profile jsonb) RETURNS boolean
LANGUAGE sql IMMUTABLE STRICT SET search_path = pg_catalog AS $$
    SELECT CASE WHEN jsonb_typeof(profile) = 'object'
        AND profile ?& ARRAY['summary', 'app_kind', 'business_model', 'primary_entities']
        AND (profile - ARRAY['summary', 'app_kind', 'business_model', 'primary_entities']) = '{}'::jsonb
        AND jsonb_typeof(profile->'primary_entities') = 'array'
    THEN jsonb_typeof(profile->'summary') = 'string'
        AND profile->>'summary' ~ '[^[:space:]]'
        AND length(profile->>'summary') <= 2000
        AND cardinality(regexp_split_to_array(
            btrim(regexp_replace(profile->>'summary', '[[:space:]]+', ' ', 'g')), ' ')) <= 80
        AND profile->>'app_kind' IN ('saas_web', 'ecommerce', 'marketplace', 'mobile_app',
            'api_service', 'developer_tool', 'game', 'internal_tool', 'other')
        AND profile->>'business_model' IN ('subscription', 'transactional', 'ads', 'free', 'unknown')
        AND jsonb_array_length(profile->'primary_entities') <= 20
        AND NOT EXISTS (
            SELECT FROM jsonb_array_elements(profile->'primary_entities') AS e(value)
            WHERE jsonb_typeof(e.value) <> 'string'
                OR (e.value #>> '{}') !~ '^[a-z][a-z0-9_]{0,63}$'
        )
        AND (SELECT count(DISTINCT e.value) FROM jsonb_array_elements(profile->'primary_entities') AS e(value))
            = jsonb_array_length(profile->'primary_entities')
    ELSE false END IS TRUE;
$$;

CREATE TABLE public.app_profile_sources (
    project_id bigint NOT NULL,
    repo_id bigint NOT NULL,
    cursor_id uuid NOT NULL DEFAULT gen_random_uuid(),
    run_id uuid,
    source_hash text CHECK (source_hash COLLATE "C" ~ '^[0-9a-f]{64}$'),
    evidence text CHECK (octet_length(evidence) <= 48000),
    turn integer NOT NULL DEFAULT 0 CHECK (turn >= 0),
    claim_key uuid,
    PRIMARY KEY (project_id, repo_id),
    FOREIGN KEY (project_id, repo_id)
        REFERENCES public.project_repositories (project_id, repo_id) ON DELETE CASCADE,
    CHECK ((run_id IS NULL) = (source_hash IS NULL)),
    CHECK (evidence IS NULL OR run_id IS NOT NULL),
    CHECK (claim_key IS NULL OR evidence IS NOT NULL)
);

CREATE TABLE public.app_profiles (
    project_id bigint NOT NULL,
    repo_id bigint NOT NULL,
    source_hash text NOT NULL CHECK (source_hash COLLATE "C" ~ '^[0-9a-f]{64}$'),
    profile jsonb NOT NULL CHECK (public.valid_app_profile(profile)),
    updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (project_id, repo_id),
    FOREIGN KEY (project_id, repo_id)
        REFERENCES public.project_repositories (project_id, repo_id) ON DELETE CASCADE
);

ALTER TABLE public.app_profile_sources ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.app_profile_sources FORCE ROW LEVEL SECURITY;
CREATE POLICY project_scope ON public.app_profile_sources
    USING (project_id = nullif(current_setting('bind.project_id', true), '')::bigint);

ALTER TABLE public.app_profiles ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.app_profiles FORCE ROW LEVEL SECURITY;
CREATE POLICY project_scope ON public.app_profiles
    USING (project_id = nullif(current_setting('bind.project_id', true), '')::bigint);

DO $$
BEGIN
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'bind_worker') THEN
        GRANT SELECT, INSERT, UPDATE ON public.app_profile_sources TO bind_worker;
        GRANT SELECT, INSERT, UPDATE, DELETE ON public.app_profiles TO bind_worker;
    END IF;
END;
$$;
