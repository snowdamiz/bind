CREATE TABLE public.sign_in_attempts (
    client_ip inet PRIMARY KEY,
    attempts timestamptz[] NOT NULL CHECK (cardinality(attempts) BETWEEN 1 AND 10)
);

CREATE INDEX sign_in_attempts_recent_idx
    ON public.sign_in_attempts ((attempts[cardinality(attempts)]));
