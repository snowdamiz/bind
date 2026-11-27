-- Keep the high-water mark when an individual ask and its results are deleted.
ALTER TABLE public.chat_threads
    ADD COLUMN result_count integer NOT NULL DEFAULT 0 CHECK (result_count BETWEEN 0 AND 999999999);
GRANT UPDATE (result_count) ON public.chat_threads TO bind_api;

CREATE TABLE public.chat_result_turns (
    project_id bigint NOT NULL,
    user_id uuid NOT NULL,
    thread_id uuid NOT NULL,
    turn_id uuid NOT NULL,
    cutoff_ns bigint NOT NULL CHECK (cutoff_ns > 0),
    registry_epoch bigint NOT NULL CHECK (registry_epoch > 0),
    deletion_epoch bigint NOT NULL CHECK (deletion_epoch >= 0),
    PRIMARY KEY (project_id, user_id, thread_id, turn_id),
    FOREIGN KEY (project_id, user_id, thread_id, turn_id)
        REFERENCES public.chat_messages (project_id, user_id, thread_id, request_id) ON DELETE CASCADE
);

CREATE TABLE public.chat_result_calls (
    project_id bigint NOT NULL,
    user_id uuid NOT NULL,
    thread_id uuid NOT NULL,
    turn_id uuid NOT NULL,
    call_index smallint NOT NULL CHECK (call_index BETWEEN 0 AND 9),
    call_digest text NOT NULL CHECK (call_digest COLLATE "C" ~ '^[0-9a-f]{64}$'),
    result_number integer NOT NULL CHECK (result_number BETWEEN 1 AND 999999999),
    preview_id uuid,
    publication_digest text CHECK (publication_digest COLLATE "C" ~ '^[0-9a-f]{64}$'),
    query_json json,
    from_ns bigint,
    until_ns bigint,
    PRIMARY KEY (project_id, user_id, thread_id, turn_id, call_index),
    UNIQUE (project_id, user_id, thread_id, result_number),
    UNIQUE (project_id, user_id, thread_id, preview_id),
    FOREIGN KEY (project_id, user_id, thread_id, turn_id)
        REFERENCES public.chat_result_turns ON DELETE CASCADE,
    CHECK (CASE WHEN publication_digest IS NOT NULL AND preview_id IS NULL THEN
      query_json IS NOT NULL AND from_ns IS NOT NULL AND until_ns IS NOT NULL
        AND from_ns >= 0 AND from_ns < until_ns
      ELSE query_json IS NULL AND from_ns IS NULL AND until_ns IS NULL END)
);

-- Plain JSON preserves positional rows, exact number tokens, and raw object evidence.
CREATE TABLE public.chat_result_payloads (
    project_id bigint NOT NULL,
    user_id uuid NOT NULL,
    thread_id uuid NOT NULL,
    result_number integer NOT NULL,
    published_ns bigint NOT NULL,
    expires_ns bigint NOT NULL CHECK (expires_ns > published_ns AND expires_ns - published_ns <= 86400000000000),
    web_json json NOT NULL CHECK (octet_length(web_json::text) <= 8388608),
    model_json json CHECK (octet_length(model_json::text) <= 2000),
    item_json json CHECK (json_typeof(item_json) = 'object' AND octet_length(item_json::text) <= 65536),
    PRIMARY KEY (project_id, user_id, thread_id, result_number),
    FOREIGN KEY (project_id, user_id, thread_id, result_number)
        REFERENCES public.chat_result_calls (project_id, user_id, thread_id, result_number) ON DELETE CASCADE
);

CREATE INDEX chat_result_payloads_expiry ON public.chat_result_payloads (expires_ns);

DO $$
DECLARE
    table_name text;
BEGIN
    FOREACH table_name IN ARRAY ARRAY['chat_result_turns', 'chat_result_calls', 'chat_result_payloads']
    LOOP
        EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', table_name);
        EXECUTE format('ALTER TABLE public.%I FORCE ROW LEVEL SECURITY', table_name);
        EXECUTE format('CREATE POLICY chat_result_scope ON public.%I TO bind_api USING (
            project_id = (SELECT public.event_visibility_project())
            AND user_id = nullif(current_setting(''bind.user_id'', true), '''')::uuid
        )', table_name);
    END LOOP;
END;
$$;

CREATE POLICY chat_result_payload_live ON public.chat_result_payloads AS RESTRICTIVE FOR SELECT TO bind_api
    USING (expires_ns > (extract(epoch FROM statement_timestamp()) * 1000000000)::bigint);

GRANT SELECT, INSERT ON public.chat_result_turns, public.chat_result_calls, public.chat_result_payloads TO bind_api;
GRANT UPDATE (publication_digest, query_json, from_ns, until_ns) ON public.chat_result_calls TO bind_api;

-- Chat admits viewers on org projects. Hold the exact membership and project
-- access rows through publication or lookup, as the dashboard editor check does.
CREATE FUNCTION public.chat_result_lock_membership(p_project bigint, p_user uuid)
RETURNS boolean LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog
AS $$
    SELECT EXISTS (
        SELECT FROM public.projects AS project
        JOIN public.memberships AS member ON member.org_id = project.org_id
        WHERE project.id = p_project AND p_project = public.event_visibility_project()
          AND member.user_id = p_user
          AND p_user = nullif(current_setting('bind.user_id', true), '')::uuid
          AND (project.access = 'org' OR member.role IN ('owner', 'admin'))
        FOR SHARE OF project, member
    )
$$;

-- Give the migration owner just the extra RLS visibility needed by the fixed
-- cleanup function, including on installations where the owner cannot bypass RLS.
CREATE POLICY chat_result_expiry_select ON public.chat_result_payloads FOR SELECT TO CURRENT_USER
    USING (expires_ns <= (extract(epoch FROM statement_timestamp()) * 1000000000)::bigint);
CREATE POLICY chat_result_expiry_delete ON public.chat_result_payloads FOR DELETE TO CURRENT_USER
    USING (expires_ns <= (extract(epoch FROM statement_timestamp()) * 1000000000)::bigint);

CREATE FUNCTION public.chat_result_purge_expired(p_limit integer) RETURNS bigint
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog
AS $$
    WITH expired AS (
        SELECT project_id, user_id, thread_id, result_number
        FROM public.chat_result_payloads
        WHERE expires_ns <= (extract(epoch FROM statement_timestamp()) * 1000000000)::bigint
        ORDER BY expires_ns
        LIMIT greatest(0, least(coalesce(p_limit, 0), 1000))
    ), removed AS (
        DELETE FROM public.chat_result_payloads AS payload USING expired
        WHERE (payload.project_id, payload.user_id, payload.thread_id, payload.result_number) =
            (expired.project_id, expired.user_id, expired.thread_id, expired.result_number)
        RETURNING 1
    )
    SELECT count(*) FROM removed
$$;

REVOKE ALL ON FUNCTION public.chat_result_lock_membership(bigint, uuid),
    public.chat_result_purge_expired(integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.chat_result_lock_membership(bigint, uuid) TO bind_api;
GRANT EXECUTE ON FUNCTION public.chat_result_purge_expired(integer) TO bind_worker;
