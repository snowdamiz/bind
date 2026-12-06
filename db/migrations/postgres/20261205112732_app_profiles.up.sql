CREATE FUNCTION public.valid_app_profile(profile jsonb) RETURNS boolean
LANGUAGE sql IMMUTABLE STRICT SECURITY INVOKER SET search_path = pg_catalog AS $$
    SELECT CASE WHEN jsonb_typeof(profile) = 'object'
        AND profile ?& ARRAY['summary', 'app_kind', 'business_model', 'primary_entities']
        AND (profile - ARRAY['summary', 'app_kind', 'business_model', 'primary_entities']) = '{}'::jsonb
        AND jsonb_typeof(profile->'primary_entities') = 'array'
    THEN jsonb_typeof(profile->'summary') = 'string'
        AND regexp_count(profile->>'summary', '[^[:space:]]+') <= 80
        AND profile->>'app_kind' IN ('saas_web', 'ecommerce', 'marketplace', 'mobile_app',
            'api_service', 'developer_tool', 'game', 'internal_tool', 'other')
        AND profile->>'business_model' IN ('subscription', 'transactional', 'ads', 'free', 'unknown')
        AND NOT EXISTS (
            SELECT FROM jsonb_array_elements(profile->'primary_entities') AS entity(value)
            WHERE jsonb_typeof(entity.value) <> 'string'
        )
    ELSE false END IS TRUE;
$$;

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

ALTER TABLE public.app_profiles ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.app_profiles FORCE ROW LEVEL SECURITY;
CREATE POLICY project_scope ON public.app_profiles
    USING (project_id = nullif(current_setting('bind.project_id', true), '')::bigint);

REVOKE ALL ON public.app_profiles FROM PUBLIC;
REVOKE ALL ON FUNCTION public.valid_app_profile(jsonb) FROM PUBLIC;
