CREATE TABLE public.github_redeliveries (
    delivery_id text COLLATE "C" PRIMARY KEY CHECK (delivery_id ~ '^[A-Za-z0-9-]{1,128}$'),
    attempts integer NOT NULL CHECK (attempts BETWEEN 0 AND 3),
    next_attempt_at timestamptz,
    oversized_event text COLLATE "C" CHECK (oversized_event ~ '^[a-z0-9_]{1,64}$'),
    oversized_repository_id bigint CHECK (oversized_repository_id > 0),
    CHECK ((attempts = 0) = (next_attempt_at IS NULL)),
    CHECK (oversized_event IS NOT NULL OR (attempts > 0 AND oversized_repository_id IS NULL))
);

CREATE FUNCTION public.reserve_github_redelivery(
    p_delivery_id text, p_oversized_event text, p_repository_id bigint
) RETURNS TABLE (decision text, attempt integer, event_name text, repository_id bigint)
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    reserved integer;
BEGIN
    IF EXISTS (SELECT FROM public.github_deliveries d WHERE d.delivery_id = p_delivery_id) THEN
        RETURN QUERY SELECT 'admitted'::text, 0, NULL::text, NULL::bigint;
        RETURN;
    END IF;

    IF p_oversized_event IS NOT NULL THEN
        INSERT INTO public.github_redeliveries AS r
            (delivery_id, attempts, oversized_event, oversized_repository_id)
        VALUES (p_delivery_id, 0, p_oversized_event, p_repository_id)
        ON CONFLICT (delivery_id) DO UPDATE
            SET oversized_event = EXCLUDED.oversized_event,
                oversized_repository_id = EXCLUDED.oversized_repository_id
            WHERE r.oversized_event IS NULL;
    ELSE
        INSERT INTO public.github_redeliveries AS r (delivery_id, attempts, next_attempt_at)
        VALUES (p_delivery_id, 1, statement_timestamp() + interval '15 minutes')
        ON CONFLICT (delivery_id) DO UPDATE
            SET attempts = r.attempts + 1, next_attempt_at = EXCLUDED.next_attempt_at
            WHERE r.attempts < 3 AND r.next_attempt_at <= statement_timestamp()
                AND r.oversized_event IS NULL
        RETURNING r.attempts INTO reserved;

        IF FOUND THEN
            RETURN QUERY SELECT 'reserved'::text, reserved, NULL::text, NULL::bigint;
            RETURN;
        END IF;
    END IF;

    RETURN QUERY
        SELECT CASE WHEN r.oversized_event IS NOT NULL THEN 'oversized'
                    WHEN r.attempts = 3 THEN 'exhausted'
                    ELSE 'deferred' END,
               0, r.oversized_event, r.oversized_repository_id
        FROM public.github_redeliveries r WHERE r.delivery_id = p_delivery_id;
END;
$$;

REVOKE ALL ON FUNCTION public.reserve_github_redelivery(text, text, bigint) FROM PUBLIC;

DO $$
BEGIN
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'bind_worker') THEN
        GRANT EXECUTE ON FUNCTION public.reserve_github_redelivery(text, text, bigint) TO bind_worker;
    END IF;
END;
$$;
