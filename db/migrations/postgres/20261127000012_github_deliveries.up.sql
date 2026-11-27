CREATE TABLE public.github_deliveries (
    delivery_id text COLLATE "C" PRIMARY KEY CHECK (delivery_id ~ '^[A-Za-z0-9-]{1,128}$'),
    event_name text COLLATE "C" NOT NULL CHECK (event_name ~ '^[a-z0-9_]{1,64}$'),
    received_at timestamptz NOT NULL DEFAULT statement_timestamp()
);

DO $$
BEGIN
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'bind_api') THEN
        GRANT INSERT (delivery_id, event_name) ON public.github_deliveries TO bind_api;
        GRANT SELECT (delivery_id) ON public.github_deliveries TO bind_api;
    END IF;
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'bind_worker') THEN
        GRANT SELECT (delivery_id) ON public.github_deliveries TO bind_worker;
    END IF;
END;
$$;
