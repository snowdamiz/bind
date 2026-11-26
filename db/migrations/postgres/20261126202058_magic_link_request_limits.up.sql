CREATE TABLE public.magic_link_request_limits (
    kind text NOT NULL CHECK (kind IN ('ip', 'email')),
    bucket text NOT NULL,
    attempts timestamptz[] NOT NULL CHECK (cardinality(attempts) BETWEEN 1 AND 20),
    PRIMARY KEY (kind, bucket)
);

CREATE INDEX magic_link_request_limits_recent_idx
    ON public.magic_link_request_limits ((attempts[cardinality(attempts)]));
