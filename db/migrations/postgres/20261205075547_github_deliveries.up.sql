-- Global delivery metadata receipt, before installation or project mapping.
CREATE TABLE public.github_deliveries (
    delivery_id text COLLATE "C" PRIMARY KEY CHECK (delivery_id ~ '^[A-Za-z0-9-]{1,128}$'),
    event_name text COLLATE "C" NOT NULL CHECK (event_name ~ '^[a-z0-9_]{1,64}$'),
    received_at timestamptz NOT NULL DEFAULT statement_timestamp()
);
