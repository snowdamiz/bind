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
