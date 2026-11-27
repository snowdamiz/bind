CREATE FUNCTION public.notification_outbox_claim_transport(p_project bigint, p_transport text) RETURNS jsonb
LANGUAGE plpgsql SET search_path = pg_catalog
AS $$
DECLARE
    denial text := public.notification_outbox_project_denial(p_project);
    due_at timestamptz := clock_timestamp();
    msg public.notification_outbox%ROWTYPE;
    route text;
BEGIN
    IF denial IS NOT NULL THEN
        RETURN jsonb_build_object('status', denial);
    END IF;

    -- A crash during attempt eight must reach dead even without a finish call.
    WITH expired AS (
        SELECT candidate.message_key
        FROM public.notification_outbox AS candidate
        JOIN public.notification_outbox_channels AS channel USING (project_id, channel_id)
        WHERE candidate.project_id = p_project AND candidate.status = 'leased'
          AND candidate.attempts = 8 AND candidate.next_attempt_at <= due_at
          AND (p_transport IS NULL OR channel.transport = p_transport)
        ORDER BY candidate.next_attempt_at, candidate.message_key
        LIMIT 32 FOR NO KEY UPDATE OF candidate SKIP LOCKED
    )
    UPDATE public.notification_outbox AS exhausted
    SET status = 'dead', next_attempt_at = NULL, lease_token = NULL, lease_expires_at = NULL, authorized_at = NULL
    FROM expired WHERE (exhausted.project_id, exhausted.message_key) = (p_project, expired.message_key);

    SELECT candidate.* INTO msg
    FROM public.notification_outbox AS candidate
    JOIN public.notification_outbox_channels AS channel USING (project_id, channel_id)
    WHERE candidate.project_id = p_project AND candidate.next_attempt_at <= due_at AND candidate.attempts < 8
      AND channel.next_claim_at <= due_at
      AND (p_transport IS NULL OR channel.transport = p_transport)
    ORDER BY candidate.next_attempt_at, candidate.message_key
    LIMIT 1 FOR NO KEY UPDATE OF candidate, channel SKIP LOCKED;
    IF NOT FOUND THEN
        RETURN '{"status":"empty"}'::jsonb;
    END IF;

    msg.lease_expires_at := clock_timestamp() + interval '30 seconds';
    SELECT transport INTO STRICT route FROM public.notification_outbox_channels
    WHERE (project_id, channel_id) = (p_project, msg.channel_id);
    IF route = 'slack' THEN
        -- Reserve the channel even if this worker dies before making a request.
        UPDATE public.notification_outbox_channels SET next_claim_at = msg.lease_expires_at
        WHERE (project_id, channel_id) = (p_project, msg.channel_id) AND next_claim_at <= due_at;
        IF NOT FOUND THEN
            RETURN '{"status":"empty"}'::jsonb;
        END IF;
    END IF;

    UPDATE public.notification_outbox SET status = 'leased', attempts = attempts + 1,
        lease_token = gen_random_uuid(), lease_expires_at = msg.lease_expires_at, authorized_at = NULL,
        next_attempt_at = msg.lease_expires_at + coalesce(public.notification_outbox_retry_delay(attempts + 1), interval '0')
    WHERE (project_id, message_key) = (p_project, msg.message_key)
    RETURNING * INTO msg;
    RETURN jsonb_build_object('status', 'claimed', 'message_key', msg.message_key,
        'channel_id', msg.channel_id, 'transport', route, 'attempt', msg.attempts,
        'lease_token', msg.lease_token, 'lease_expires_at', msg.lease_expires_at);
END;
$$;

CREATE OR REPLACE FUNCTION public.notification_outbox_claim(p_project bigint) RETURNS jsonb
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog
AS $$
    SELECT public.notification_outbox_claim_transport(p_project, NULL)
$$;

CREATE FUNCTION public.notification_outbox_claim_email(p_project bigint) RETURNS jsonb
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog
AS $$
    SELECT public.notification_outbox_claim_transport(p_project, 'email')
$$;

-- This wake hint takes no row leases. The claim rechecks authority and eligibility.
CREATE FUNCTION public.notification_outbox_email_due(p_project bigint) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
BEGIN
    IF public.notification_outbox_project_denial(p_project) IS NOT NULL THEN
        RETURN '{"due":false}'::jsonb;
    END IF;
    RETURN jsonb_build_object('due', EXISTS (
        SELECT FROM public.notification_outbox AS candidate
        JOIN public.notification_outbox_channels AS channel USING (project_id, channel_id)
        WHERE candidate.project_id = p_project AND channel.transport = 'email'
          AND candidate.next_attempt_at <= statement_timestamp()
          AND (candidate.attempts = 8 OR channel.next_claim_at <= statement_timestamp())
    ));
END;
$$;

REVOKE ALL ON FUNCTION public.notification_outbox_claim_transport(bigint, text),
    public.notification_outbox_claim_email(bigint), public.notification_outbox_email_due(bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.notification_outbox_claim_email(bigint),
    public.notification_outbox_email_due(bigint) TO bind_worker;
