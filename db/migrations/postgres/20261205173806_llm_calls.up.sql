-- Finalized call facts only. A guard-blocked row represents no provider call.
-- No admission, reservation, dispatch authorization or spend policy is implied.
CREATE TABLE public.llm_calls (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    project_id bigint NOT NULL REFERENCES public.projects (id) ON DELETE CASCADE,
    run_id uuid NOT NULL,
    turn integer NOT NULL CHECK (turn >= 0),
    call_id uuid NOT NULL,
    purpose text NOT NULL CHECK (purpose COLLATE "C" ~ '^[a-z][a-z0-9_]*(\.[a-z][a-z0-9_]*)*$'
        AND length(purpose) <= 80),
    tier text NOT NULL CHECK (tier IN ('fast', 'strong')),
    model text NOT NULL CHECK (model COLLATE "C" ~ '^[a-zA-Z0-9_./:@-]{1,160}$'),
    provider text CHECK (provider COLLATE "C" ~ '^[a-zA-Z0-9_./:@-]{1,160}$'),
    shapes integer NOT NULL CHECK (shapes >= 0),
    started_at timestamptz NOT NULL,
    finalized_at timestamptz NOT NULL,
    status text NOT NULL CHECK (status IN (
        'ok', 'timeout', 'guard_blocked', 'invalid_json', 'length', 'provider_error'
    )),
    http_status integer CHECK (http_status BETWEEN 100 AND 599),
    prompt_tokens integer CHECK (prompt_tokens >= 0),
    cached_tokens integer CHECK (cached_tokens >= 0 AND cached_tokens <= prompt_tokens),
    completion_tokens integer CHECK (completion_tokens >= 0),
    reasoning_tokens integer CHECK (reasoning_tokens >= 0 AND reasoning_tokens <= completion_tokens),
    -- Keep the exact provider decimal without rounding to a fixed scale.
    -- NULL means unreported, not free. The same applies to unknown token counts.
    cost_usd numeric CHECK (cost_usd >= 0 AND cost_usd < 'Infinity'::numeric),
    latency_ms integer CHECK (latency_ms >= 0),
    finish_reason text CHECK (finish_reason COLLATE "C" ~ '^[a-zA-Z0-9_-]{1,64}$'),
    -- Use the same call ID on a database replay, a new ID on an actual retry.
    -- The owning run and turn are not provider-call identities.
    CONSTRAINT llm_calls_call_key UNIQUE (project_id, call_id),
    CONSTRAINT llm_calls_time_order CHECK (finalized_at >= started_at),
    CONSTRAINT llm_calls_blocked_facts CHECK (status <> 'guard_blocked' OR (
        provider IS NULL AND http_status IS NULL AND finish_reason IS NULL
        AND prompt_tokens = 0 AND cached_tokens = 0
        AND completion_tokens = 0 AND reasoning_tokens = 0 AND cost_usd = 0
    ) IS TRUE),
    CHECK (http_status NOT IN (402, 403, 404) OR status = 'provider_error')
);

CREATE INDEX llm_calls_project_started_idx ON public.llm_calls (project_id, started_at, id);
CREATE INDEX llm_calls_project_turn_idx ON public.llm_calls (project_id, run_id, turn);

ALTER TABLE public.llm_calls ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.llm_calls FORCE ROW LEVEL SECURITY;
CREATE POLICY llm_calls_project ON public.llm_calls
    USING (project_id = nullif(current_setting('bind.project_id', true), '')::bigint);

-- Runtime data access is a separate, unqualified dependency.
REVOKE ALL ON public.llm_calls FROM PUBLIC;
REVOKE ALL ON SEQUENCE public.llm_calls_id_seq FROM PUBLIC;
