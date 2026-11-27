CREATE TABLE public.chat_ask_admissions (
    admitted_at timestamptz NOT NULL,
    id bigint GENERATED ALWAYS AS IDENTITY,
    user_id uuid NOT NULL,
    project_id bigint NOT NULL,
    PRIMARY KEY (admitted_at, id)
);

CREATE INDEX chat_ask_admissions_user_recent ON public.chat_ask_admissions (user_id, admitted_at);
CREATE INDEX chat_ask_admissions_project_recent ON public.chat_ask_admissions (project_id, admitted_at);

CREATE FUNCTION public.chat_ask_within_limits(p_user uuid, p_project bigint, checked_at timestamptz)
RETURNS boolean LANGUAGE sql STABLE SET search_path = pg_catalog
AS $$
    SELECT (
        SELECT count(*) < 200
            AND count(*) FILTER (WHERE admitted_at > checked_at - interval '10 minutes') < 20
        FROM public.chat_ask_admissions
        WHERE user_id = p_user AND admitted_at > checked_at - interval '24 hours'
    ) AND (
        SELECT count(*) < 60 FROM public.chat_ask_admissions
        WHERE project_id = p_project AND admitted_at > checked_at - interval '10 minutes'
    )
$$;

CREATE FUNCTION public.chat_reserve_ask(p_user uuid, p_project bigint)
RETURNS boolean LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    accepted_at timestamptz;
BEGIN
    IF p_user IS NULL OR p_user IS DISTINCT FROM nullif(current_setting('bind.user_id', true), '')::uuid
        OR p_project IS NULL OR p_project IS DISTINCT FROM nullif(current_setting('bind.project_id', true), '')::bigint THEN
        RAISE EXCEPTION 'chat ask scope mismatch' USING ERRCODE = '42501';
    END IF;
    IF current_setting('transaction_isolation') <> 'read committed' THEN
        RAISE EXCEPTION 'chat ask admission requires read committed' USING ERRCODE = '55000';
    END IF;

    -- All writers take the user lock before the project lock. The next statement
    -- gets a fresh snapshot and samples the clock after both lock waits.
    PERFORM pg_advisory_xact_lock(2026112701, hashtext(p_user::text));
    PERFORM pg_advisory_xact_lock(2026112702, (p_project - 2147483648)::integer);

    WITH checked AS MATERIALIZED (SELECT clock_timestamp() AS at)
    INSERT INTO public.chat_ask_admissions (admitted_at, user_id, project_id)
    SELECT at, p_user, p_project FROM checked
    WHERE public.chat_ask_within_limits(p_user, p_project, at)
    RETURNING admitted_at INTO accepted_at;

    IF accepted_at IS NULL THEN
        RETURN false;
    END IF;

    -- A charge outlives message deletion. Reclaim expired charges globally in
    -- small batches as new asks commit, skipping other transactions' batches.
    WITH expired AS (
        SELECT admitted_at, id FROM public.chat_ask_admissions
        WHERE admitted_at <= accepted_at - interval '24 hours'
        ORDER BY admitted_at, id LIMIT 64 FOR UPDATE SKIP LOCKED
    )
    DELETE FROM public.chat_ask_admissions AS charge USING expired
    WHERE (charge.admitted_at, charge.id) = (expired.admitted_at, expired.id);

    RETURN true;
END
$$;

REVOKE ALL ON public.chat_ask_admissions FROM PUBLIC, bind_api;
REVOKE ALL ON FUNCTION public.chat_ask_within_limits(uuid, bigint, timestamptz),
    public.chat_reserve_ask(uuid, bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.chat_reserve_ask(uuid, bigint) TO bind_api;
