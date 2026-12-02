CREATE TABLE public.projects (
    -- Match the positive range of ClickHouse UInt32 project_id.
    id bigint GENERATED ALWAYS AS IDENTITY (MAXVALUE 4294967295) PRIMARY KEY
        CHECK (id BETWEEN 1 AND 4294967295),
    org_id uuid NOT NULL REFERENCES public.organizations (id) ON DELETE CASCADE,
    slug text NOT NULL CHECK (slug COLLATE "C" ~ '^[a-z0-9]+(-[a-z0-9]+)*$'),
    name text NOT NULL CHECK (btrim(name) <> ''),
    access text NOT NULL DEFAULT 'org' CHECK (access IN ('org', 'restricted')),
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    UNIQUE (org_id, slug)
);

CREATE TABLE public.environments (
    project_id bigint NOT NULL REFERENCES public.projects (id) ON DELETE CASCADE,
    name text NOT NULL CHECK (btrim(name) <> ''),
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (project_id, name)
);

CREATE TABLE public.ingest_keys (
    key_id text PRIMARY KEY CHECK (key_id COLLATE "C" ~ '^[0-9A-Za-z]{8}$'),
    key_hash bytea UNIQUE NOT NULL CHECK (octet_length(key_hash) = 32),
    project_id bigint NOT NULL REFERENCES public.projects (id) ON DELETE CASCADE,
    key_type text NOT NULL CHECK (key_type IN ('public', 'server')),
    slot smallint NOT NULL CHECK (slot IN (1, 2)),
    env text,
    service text CHECK (btrim(service) <> ''),
    daily_byte_cap bigint CHECK (daily_byte_cap > 0),
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    last_used_at timestamptz CHECK (last_used_at >= created_at),
    revoked_at timestamptz CHECK (revoked_at >= created_at),
    FOREIGN KEY (project_id, env) REFERENCES public.environments (project_id, name),
    CHECK (key_type <> 'public' OR (env IS NOT NULL AND service IS NOT NULL))
);

CREATE INDEX ingest_keys_project_env_idx ON public.ingest_keys (project_id, env);
CREATE UNIQUE INDEX ingest_keys_active_slot_idx
    ON public.ingest_keys (project_id, key_type, slot) WHERE revoked_at IS NULL;

ALTER TABLE public.projects ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.projects FORCE ROW LEVEL SECURITY;
CREATE POLICY projects_scope ON public.projects
    USING (org_id = nullif(current_setting('bind.org_id', true), '')::uuid);

ALTER TABLE public.environments ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.environments FORCE ROW LEVEL SECURITY;
CREATE POLICY environments_scope ON public.environments
    USING (project_id = nullif(current_setting('bind.project_id', true), '')::bigint);

ALTER TABLE public.ingest_keys ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.ingest_keys FORCE ROW LEVEL SECURITY;
CREATE POLICY ingest_keys_scope ON public.ingest_keys
    USING (
        current_user <> 'bind_gateway'
        AND project_id = nullif(current_setting('bind.project_id', true), '')::bigint
    );

-- Deployment grants the dedicated gateway login SELECT for its cross-project cache refresh.
CREATE POLICY ingest_keys_gateway_refresh ON public.ingest_keys
    FOR SELECT USING (current_user = 'bind_gateway' AND revoked_at IS NULL);
