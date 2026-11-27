DROP FUNCTION public.notification_outbox_email_due(bigint);
DROP FUNCTION public.notification_outbox_claim_email(bigint);

CREATE OR REPLACE FUNCTION public.notification_outbox_claim(p_project bigint) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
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
        SELECT message_key FROM public.notification_outbox
        WHERE project_id = p_project AND status = 'leased' AND attempts = 8 AND next_attempt_at <= due_at
        ORDER BY next_attempt_at, message_key
        LIMIT 32 FOR NO KEY UPDATE SKIP LOCKED
    )
    UPDATE public.notification_outbox AS exhausted
    SET status = 'dead', next_attempt_at = NULL, lease_token = NULL, lease_expires_at = NULL, authorized_at = NULL
    FROM expired WHERE (exhausted.project_id, exhausted.message_key) = (p_project, expired.message_key);

    SELECT candidate.* INTO msg
    FROM public.notification_outbox AS candidate
    JOIN public.notification_outbox_channels AS channel USING (project_id, channel_id)
    WHERE candidate.project_id = p_project AND candidate.next_attempt_at <= due_at AND candidate.attempts < 8
      AND channel.next_claim_at <= due_at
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

DROP FUNCTION public.notification_outbox_claim_transport(bigint, text);
