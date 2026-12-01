CREATE TABLE public.organizations (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid()
        CHECK (id <> '00000000-0000-0000-0000-000000000000'),
    slug text UNIQUE NOT NULL CHECK (slug COLLATE "C" ~ '^[a-z0-9]+(-[a-z0-9]+)*$'),
    name text NOT NULL CHECK (btrim(name) <> ''),
    stripe_customer_id text UNIQUE,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP
);

CREATE TABLE public.users (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    display_name text,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP
);

CREATE TABLE public.memberships (
    org_id uuid NOT NULL REFERENCES public.organizations (id) ON DELETE CASCADE,
    user_id uuid NOT NULL REFERENCES public.users (id) ON DELETE CASCADE,
    role text NOT NULL CHECK (role IN ('owner', 'admin', 'member', 'viewer')),
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (org_id, user_id)
);

CREATE INDEX memberships_user_id_idx ON public.memberships (user_id);

-- The opaque cookie is hashed before lookup. Global authentication precedes tenant scoping.
CREATE TABLE public.sessions (
    token_hash bytea PRIMARY KEY CHECK (octet_length(token_hash) = 32),
    user_id uuid NOT NULL REFERENCES public.users (id) ON DELETE CASCADE,
    authenticated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    last_seen_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CHECK (authenticated_at <= created_at AND created_at <= last_seen_at)
);

CREATE INDEX sessions_user_id_idx ON public.sessions (user_id);
CREATE INDEX sessions_last_seen_at_idx ON public.sessions (last_seen_at);
CREATE INDEX sessions_authenticated_at_idx ON public.sessions (authenticated_at);

ALTER TABLE public.organizations ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.organizations FORCE ROW LEVEL SECURITY;
CREATE POLICY organizations_scope ON public.organizations
    USING (id = nullif(current_setting('bind.org_id', true), '')::uuid);

ALTER TABLE public.memberships ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.memberships FORCE ROW LEVEL SECURITY;
CREATE POLICY memberships_scope ON public.memberships
    USING (org_id = nullif(current_setting('bind.org_id', true), '')::uuid);
