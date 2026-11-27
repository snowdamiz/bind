CREATE TABLE public.github_budget (
    installation_id bigint PRIMARY KEY CHECK (installation_id > 0),
    remaining bigint NOT NULL CHECK (remaining >= 0),
    reset_ms bigint NOT NULL CHECK (reset_ms > 0),
    reported_remaining bigint CHECK (reported_remaining >= 0),
    retry_ms bigint NOT NULL DEFAULT 0 CHECK (retry_ms >= 0),
    observation_version bigint NOT NULL DEFAULT 0 CHECK (observation_version >= 0)
);

DO $grant$
BEGIN
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'bind_worker') THEN
        GRANT SELECT, INSERT, UPDATE ON public.github_budget TO bind_worker;
    END IF;
END
$grant$;
