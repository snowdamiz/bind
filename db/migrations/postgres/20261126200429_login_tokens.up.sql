CREATE TABLE public.login_tokens (
    token_hash bytea PRIMARY KEY CHECK (octet_length(token_hash) = 32),
    nonce_hash bytea NOT NULL CHECK (octet_length(nonce_hash) = 32),
    user_id uuid NOT NULL REFERENCES public.users (id) ON DELETE CASCADE,
    email text NOT NULL,
    created_at timestamptz NOT NULL,
    expires_at timestamptz NOT NULL,
    CHECK (expires_at = created_at + interval '15 minutes')
);

CREATE INDEX login_tokens_expires_at_idx ON public.login_tokens (expires_at);
CREATE INDEX login_tokens_user_id_idx ON public.login_tokens (user_id);
