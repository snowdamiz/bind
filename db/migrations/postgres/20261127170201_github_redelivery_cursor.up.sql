CREATE TABLE public.github_redelivery_cursor (
    singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
    cursor text NOT NULL DEFAULT '' CHECK (octet_length(cursor) <= 512),
    cursor_updated_at timestamptz NOT NULL DEFAULT statement_timestamp(),
    resume_at_ms bigint NOT NULL DEFAULT 0 CHECK (resume_at_ms >= 0)
);

INSERT INTO public.github_redelivery_cursor DEFAULT VALUES;

DO $$
BEGIN
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'bind_worker') THEN
        GRANT SELECT, UPDATE (cursor, cursor_updated_at, resume_at_ms)
            ON public.github_redelivery_cursor TO bind_worker;
    END IF;
END;
$$;
