CREATE TABLE public.identities (
    provider text NOT NULL CHECK (provider <> ''),
    subject text NOT NULL CHECK (subject <> ''),
    user_id uuid NOT NULL REFERENCES public.users (id) ON DELETE CASCADE,
    email text NOT NULL CHECK (email <> ''),
    email_verified boolean NOT NULL DEFAULT false,
    PRIMARY KEY (provider, subject)
);

CREATE INDEX identities_verified_email_idx
    ON public.identities (lower(email COLLATE "C")) WHERE email_verified;
CREATE INDEX identities_user_id_idx ON public.identities (user_id);

CREATE TABLE public.github_oauth_states (
    state_hash bytea PRIMARY KEY CHECK (octet_length(state_hash) = 32),
    browser_hash bytea NOT NULL CHECK (octet_length(browser_hash) = 32),
    return_to text NOT NULL,
    expires_at timestamptz NOT NULL
);

CREATE INDEX github_oauth_states_expires_at_idx ON public.github_oauth_states (expires_at);

DO $$
BEGIN
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'bind_api') THEN
        GRANT SELECT, INSERT, DELETE ON public.github_oauth_states TO bind_api;
        GRANT SELECT ON public.identities TO bind_api;
        GRANT INSERT (provider, subject, user_id, email, email_verified),
              UPDATE (email, email_verified) ON public.identities TO bind_api;
        GRANT SELECT (id), INSERT (display_name) ON public.users TO bind_api;
        GRANT SELECT (token_hash), DELETE ON public.sessions TO bind_api;
        GRANT INSERT (token_hash, user_id, authenticated_at, created_at, last_seen_at)
            ON public.sessions TO bind_api;
        GRANT SELECT, INSERT, UPDATE ON public.sign_in_attempts TO bind_api;
        GRANT SELECT ON public.audit_log TO bind_api;
        GRANT INSERT (actor_type, actor_id, action, target_type, target_id, client_address, user_agent, metadata)
            ON public.audit_log TO bind_api;
    END IF;
END
$$;
