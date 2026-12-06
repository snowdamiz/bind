CREATE TABLE public.personal_api_tokens (
    key_id text PRIMARY KEY CHECK (key_id COLLATE "C" ~ '^[0-9A-Za-z]{8}$'),
    key_prefix text NOT NULL DEFAULT 'bpat_' CHECK (key_prefix = 'bpat_'),
    key_hash bytea UNIQUE NOT NULL CHECK (octet_length(key_hash) = 32),
    org_id uuid NOT NULL,
    user_id uuid NOT NULL,
    scopes text[] COLLATE "C" NOT NULL CHECK (
        array_position(scopes, NULL) IS NULL
        AND scopes <@ ARRAY[
            'registry:read', 'registry:write', 'drift:read', 'suggest:read',
            'logs:read', 'query:run', 'dashboards:read', 'dashboards:write',
            'alerts:read', 'alerts:write'
        ]::text[]
    ),
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    expires_at timestamptz NOT NULL DEFAULT (CURRENT_TIMESTAMP + interval '90 days')
        CHECK (expires_at > created_at),
    last_used_at timestamptz CHECK (last_used_at >= created_at),
    revoked_at timestamptz CHECK (revoked_at >= created_at),
    FOREIGN KEY (org_id, user_id) REFERENCES public.memberships (org_id, user_id) ON DELETE CASCADE
);

CREATE INDEX personal_api_tokens_membership_idx ON public.personal_api_tokens (org_id, user_id);

CREATE TABLE public.project_api_tokens (
    key_id text PRIMARY KEY CHECK (key_id COLLATE "C" ~ '^[0-9A-Za-z]{8}$'),
    key_prefix text NOT NULL DEFAULT 'bprj_' CHECK (key_prefix = 'bprj_'),
    key_hash bytea UNIQUE NOT NULL CHECK (octet_length(key_hash) = 32),
    project_id bigint NOT NULL REFERENCES public.projects (id) ON DELETE CASCADE,
    scopes text[] COLLATE "C" NOT NULL CHECK (
        array_position(scopes, NULL) IS NULL
        AND scopes <@ ARRAY[
            'registry:read', 'registry:write', 'drift:read', 'suggest:read',
            'logs:read', 'query:run', 'dashboards:read', 'dashboards:write',
            'alerts:read', 'alerts:write'
        ]::text[]
    ),
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    expires_at timestamptz CHECK (expires_at > created_at),
    last_used_at timestamptz CHECK (last_used_at >= created_at),
    revoked_at timestamptz CHECK (revoked_at >= created_at)
);

CREATE INDEX project_api_tokens_project_idx ON public.project_api_tokens (project_id);

ALTER TABLE public.personal_api_tokens ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.personal_api_tokens FORCE ROW LEVEL SECURITY;
CREATE POLICY personal_api_tokens_scope ON public.personal_api_tokens
    USING (org_id = nullif(current_setting('bind.org_id', true), '')::uuid);

ALTER TABLE public.project_api_tokens ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.project_api_tokens FORCE ROW LEVEL SECURITY;
CREATE POLICY project_api_tokens_scope ON public.project_api_tokens
    USING (project_id = nullif(current_setting('bind.project_id', true), '')::bigint);

-- key_hash stores the SHA-256 of the full credential, never its text value.
-- Runtime privileges and authorization belong to the separate integration.
REVOKE ALL ON public.personal_api_tokens, public.project_api_tokens FROM PUBLIC;
