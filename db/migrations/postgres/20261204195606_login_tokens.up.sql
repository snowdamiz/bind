CREATE TABLE public.login_tokens (
    token_hash bytea PRIMARY KEY CHECK (octet_length(token_hash) = 32),
    nonce_hash bytea NOT NULL CHECK (octet_length(nonce_hash) = 32),
    email text NOT NULL CHECK (email <> ''),
    return_to text NOT NULL,
    created_at timestamptz NOT NULL,
    expires_at timestamptz NOT NULL,
    consumed_at timestamptz,
    CHECK (expires_at = created_at + interval '15 minutes'),
    CHECK (consumed_at IS NULL OR (consumed_at >= created_at AND consumed_at < expires_at))
);

CREATE INDEX login_tokens_expires_at_idx ON public.login_tokens (expires_at);

CREATE TABLE public.magic_link_request_attempts (
    scope text NOT NULL CHECK (scope IN ('email', 'client')),
    bucket text NOT NULL CHECK (bucket <> ''),
    attempts timestamptz[] NOT NULL,
    PRIMARY KEY (scope, bucket),
    CHECK (cardinality(attempts) BETWEEN 1 AND CASE scope WHEN 'email' THEN 5 ELSE 20 END)
);

CREATE INDEX magic_link_request_attempts_recent_idx
    ON public.magic_link_request_attempts ((attempts[cardinality(attempts)]));

DO $$
BEGIN
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'bind_api') THEN
        GRANT SELECT, INSERT, UPDATE (consumed_at), DELETE ON public.login_tokens TO bind_api;
        GRANT SELECT, INSERT, UPDATE (attempts), DELETE ON public.magic_link_request_attempts TO bind_api;
    END IF;
END
$$;
