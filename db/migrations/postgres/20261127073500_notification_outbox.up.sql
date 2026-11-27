CREATE TABLE public.notification_outbox_channels (
    project_id bigint NOT NULL REFERENCES public.projects ON DELETE CASCADE,
    channel_id text COLLATE "C" NOT NULL,
    transport text NOT NULL CHECK (transport IN ('email', 'slack', 'webhook')),
    next_claim_at timestamptz NOT NULL DEFAULT '-infinity',
    PRIMARY KEY (project_id, channel_id)
);

CREATE TABLE public.notification_outbox (
    project_id bigint NOT NULL,
    message_key text COLLATE "C" NOT NULL UNIQUE,
    source_id uuid NOT NULL,
    channel_id text COLLATE "C" NOT NULL,
    kind text NOT NULL CHECK (kind IN ('firing', 'resolved', 'renotify', 'digest', 'test')),
    sequence bigint NOT NULL CHECK (sequence > 0),
    payload jsonb NOT NULL CHECK (jsonb_typeof(payload) = 'object'),
    status text NOT NULL DEFAULT 'queued' CHECK (status IN ('queued', 'leased', 'sent', 'dead')),
    attempts integer NOT NULL DEFAULT 0 CHECK (attempts BETWEEN 0 AND 8),
    next_attempt_at timestamptz DEFAULT clock_timestamp(),
    lease_token uuid,
    lease_expires_at timestamptz,
    authorized_at timestamptz,
    PRIMARY KEY (project_id, message_key),
    FOREIGN KEY (project_id, channel_id) REFERENCES public.notification_outbox_channels ON DELETE CASCADE,
    CHECK ((next_attempt_at IS NOT NULL) = (status IN ('queued', 'leased'))),
    CHECK ((lease_token IS NOT NULL) = (status = 'leased')),
    CHECK ((lease_expires_at IS NOT NULL) = (status = 'leased')),
    CHECK (authorized_at IS NULL OR status = 'leased'),
    CHECK (status <> 'queued' OR attempts < 8)
);

CREATE INDEX notification_outbox_due ON public.notification_outbox (project_id, next_attempt_at, message_key)
    WHERE next_attempt_at IS NOT NULL;
CREATE INDEX notification_outbox_channel ON public.notification_outbox (project_id, channel_id);

CREATE TABLE public.notification_outbox_receipts (
    project_id bigint NOT NULL,
    message_key text COLLATE "C" NOT NULL,
    lease_token uuid NOT NULL,
    outcome text NOT NULL CHECK (outcome IN ('sent', 'retry', 'dead')),
    retry_after_seconds integer,
    result jsonb NOT NULL,
    PRIMARY KEY (project_id, message_key, lease_token),
    FOREIGN KEY (project_id, message_key) REFERENCES public.notification_outbox ON DELETE CASCADE
);

DO $$
DECLARE
    relation text;
BEGIN
    FOREACH relation IN ARRAY ARRAY['notification_outbox_channels', 'notification_outbox',
                                     'notification_outbox_receipts'] LOOP
        EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', relation);
        EXECUTE format('ALTER TABLE public.%I FORCE ROW LEVEL SECURITY', relation);
        EXECUTE format('CREATE POLICY project_scope ON public.%I
            USING (project_id = (SELECT public.event_visibility_project()))', relation);
        EXECUTE format('REVOKE ALL ON public.%I FROM PUBLIC, bind_worker', relation);
    END LOOP;
END;
$$;

CREATE FUNCTION public.notification_outbox_project_denial(p_project bigint) RETURNS text
LANGUAGE plpgsql SET search_path = pg_catalog
AS $$
BEGIN
    IF p_project IS NULL OR p_project IS DISTINCT FROM public.event_visibility_project() THEN
        RETURN 'scope_denied';
    END IF;
    -- Take a fresh statement snapshot after acquiring the deletion epoch lock.
    IF public.alert_incident_lock_epoch(p_project) IS NULL THEN
        RETURN 'project_authority_changed';
    END IF;
    IF NOT public.gateway_accepts_project_keys(p_project) THEN
        RETURN 'project_authority_changed';
    END IF;
    RETURN NULL;
END;
$$;

CREATE FUNCTION public.notification_outbox_retry_delay(p_completed_attempt integer) RETURNS interval
LANGUAGE sql IMMUTABLE STRICT SET search_path = pg_catalog
AS $$
    SELECT (ARRAY[interval '5 seconds', interval '30 seconds', interval '2 minutes',
                  interval '5 minutes', interval '15 minutes', interval '30 minutes',
                  interval '1 hour'])[p_completed_attempt]
$$;

CREATE FUNCTION public.notification_outbox_enqueue(
    p_project bigint, p_source uuid, p_channel text, p_transport text,
    p_kind text, p_sequence bigint, p_payload jsonb
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    denial text := public.notification_outbox_project_denial(p_project);
    key text;
BEGIN
    IF denial IS NOT NULL THEN
        RETURN jsonb_build_object('status', denial);
    END IF;
    IF p_source IS NULL OR p_channel IS NULL OR octet_length(p_channel) NOT BETWEEN 1 AND 128
        OR btrim(p_channel) <> p_channel OR p_transport IS NULL OR p_transport NOT IN ('email', 'slack', 'webhook')
        OR p_kind IS NULL OR p_kind NOT IN ('firing', 'resolved', 'renotify', 'digest', 'test')
        OR p_sequence IS NULL OR p_sequence <= 0 OR jsonb_typeof(p_payload) IS DISTINCT FROM 'object' THEN
        RETURN jsonb_build_object('status', 'invalid_message');
    END IF;
    IF p_kind IN ('firing', 'resolved', 'renotify') AND NOT EXISTS (
        SELECT FROM public.incident_events AS event
        WHERE (event.project_id, event.incident_id, event.sequence) = (p_project, p_source, p_sequence)
          AND event.disposition = p_kind
    ) THEN
        RETURN jsonb_build_object('status', 'ineligible_event');
    END IF;

    INSERT INTO public.notification_outbox_channels (project_id, channel_id, transport)
    VALUES (p_project, p_channel, p_transport)
    ON CONFLICT (project_id, channel_id) DO NOTHING;
    IF NOT EXISTS (
        SELECT FROM public.notification_outbox_channels AS channel
        WHERE (channel.project_id, channel.channel_id, channel.transport) = (p_project, p_channel, p_transport)
    ) THEN
        RETURN jsonb_build_object('status', 'channel_transport_conflict');
    END IF;

    key := encode(sha256(convert_to(jsonb_build_array(p_project, p_source, p_channel, p_kind, p_sequence)::text,
                                   'UTF8')), 'hex');
    INSERT INTO public.notification_outbox (project_id, message_key, source_id, channel_id, kind, sequence, payload)
    VALUES (p_project, key, p_source, p_channel, p_kind, p_sequence, p_payload)
    ON CONFLICT (message_key) DO NOTHING;
    RETURN jsonb_build_object('status', CASE WHEN FOUND THEN 'enqueued' ELSE 'duplicate' END, 'message_key', key);
END;
$$;

CREATE FUNCTION public.notification_outbox_read(p_project bigint, p_key text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    denial text := public.notification_outbox_project_denial(p_project);
    result jsonb;
BEGIN
    IF denial IS NOT NULL THEN
        RETURN jsonb_build_object('status', denial);
    END IF;
    SELECT jsonb_build_object('status', msg.status, 'attempt', msg.attempts, 'next_attempt_at', msg.next_attempt_at)
    INTO result FROM public.notification_outbox AS msg
    WHERE (msg.project_id, msg.message_key) = (p_project, p_key);
    RETURN coalesce(result, '{"status":"not_found"}'::jsonb);
END;
$$;

CREATE FUNCTION public.notification_outbox_claim(p_project bigint) RETURNS jsonb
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

CREATE FUNCTION public.notification_outbox_authorize(p_project bigint, p_key text, p_lease uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    denial text := public.notification_outbox_project_denial(p_project);
    msg public.notification_outbox%ROWTYPE;
    route text;
    send_at timestamptz;
BEGIN
    IF denial IS NOT NULL THEN
        RETURN jsonb_build_object('status', denial);
    END IF;
    SELECT * INTO msg FROM public.notification_outbox
    WHERE (project_id, message_key, lease_token) = (p_project, p_key, p_lease)
    FOR NO KEY UPDATE;
    send_at := clock_timestamp();
    -- Leave the full ten-second provider budget inside the lease.
    IF NOT FOUND OR msg.lease_expires_at <= send_at + interval '10 seconds' THEN
        RETURN '{"status":"stale_lease"}'::jsonb;
    END IF;
    IF msg.authorized_at IS NOT NULL THEN
        RETURN '{"status":"already_authorized"}'::jsonb;
    END IF;

    UPDATE public.notification_outbox SET authorized_at = send_at
    WHERE (project_id, message_key) = (p_project, p_key);
    SELECT transport INTO STRICT route FROM public.notification_outbox_channels
    WHERE (project_id, channel_id) = (p_project, msg.channel_id);
    RETURN jsonb_build_object('status', 'authorized', 'message_key', msg.message_key,
        'source_id', msg.source_id, 'sequence', msg.sequence::text, 'kind', msg.kind,
        'channel_id', msg.channel_id, 'transport', route, 'payload', msg.payload);
END;
$$;

CREATE FUNCTION public.notification_outbox_finish(
    p_project bigint, p_key text, p_lease uuid, p_outcome text, p_retry_after_seconds integer
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    denial text := public.notification_outbox_project_denial(p_project);
    msg public.notification_outbox%ROWTYPE;
    receipt public.notification_outbox_receipts%ROWTYPE;
    route text;
    finished_at timestamptz;
    result jsonb;
BEGIN
    IF denial IS NOT NULL THEN
        RETURN jsonb_build_object('status', denial);
    END IF;
    IF p_outcome IS NULL OR p_outcome NOT IN ('sent', 'retry', 'dead')
        OR (p_retry_after_seconds IS NOT NULL AND (p_outcome <> 'retry' OR p_retry_after_seconds < 0)) THEN
        RETURN '{"status":"invalid_result"}'::jsonb;
    END IF;

    SELECT * INTO msg FROM public.notification_outbox
    WHERE (project_id, message_key) = (p_project, p_key) FOR NO KEY UPDATE;
    IF NOT FOUND THEN
        RETURN '{"status":"stale_lease"}'::jsonb;
    END IF;
    SELECT * INTO receipt FROM public.notification_outbox_receipts
    WHERE (project_id, message_key, lease_token) = (p_project, p_key, p_lease);
    IF FOUND THEN
        IF (receipt.outcome, receipt.retry_after_seconds) IS DISTINCT FROM (p_outcome, p_retry_after_seconds) THEN
            RETURN '{"status":"receipt_conflict"}'::jsonb;
        END IF;
        RETURN receipt.result;
    END IF;
    IF p_lease IS NULL OR msg.lease_token IS DISTINCT FROM p_lease OR msg.lease_expires_at <= clock_timestamp() THEN
        RETURN '{"status":"stale_lease"}'::jsonb;
    END IF;
    SELECT transport INTO STRICT route FROM public.notification_outbox_channels
    WHERE (project_id, channel_id) = (p_project, msg.channel_id);
    IF (p_outcome = 'sent' AND msg.authorized_at IS NULL)
        OR (p_retry_after_seconds IS NOT NULL AND (route <> 'slack' OR msg.authorized_at IS NULL)) THEN
        RETURN '{"status":"invalid_result"}'::jsonb;
    END IF;
    IF route = 'slack' THEN
        PERFORM FROM public.notification_outbox_channels
        WHERE (project_id, channel_id) = (p_project, msg.channel_id) FOR NO KEY UPDATE;
    END IF;
    finished_at := clock_timestamp();
    IF msg.lease_expires_at <= finished_at THEN
        RETURN '{"status":"stale_lease"}'::jsonb;
    END IF;

    IF route = 'slack' THEN
        -- Pace from the recorded result so the interval also covers a delayed request start.
        UPDATE public.notification_outbox_channels
        SET next_claim_at = finished_at + make_interval(secs => greatest(coalesce(p_retry_after_seconds, 0),
            CASE WHEN msg.authorized_at IS NOT NULL THEN 1 ELSE 0 END))
        WHERE (project_id, channel_id) = (p_project, msg.channel_id);
    END IF;
    msg.status := CASE WHEN p_outcome = 'sent' THEN 'sent'
                       WHEN p_outcome = 'dead' OR msg.attempts = 8 THEN 'dead' ELSE 'queued' END;
    msg.next_attempt_at := CASE WHEN msg.status = 'queued' THEN finished_at +
        greatest(public.notification_outbox_retry_delay(msg.attempts), make_interval(secs => coalesce(p_retry_after_seconds, 0)))
        END;
    UPDATE public.notification_outbox SET status = msg.status, next_attempt_at = msg.next_attempt_at,
        lease_token = NULL, lease_expires_at = NULL, authorized_at = NULL
    WHERE (project_id, message_key) = (p_project, p_key);

    result := jsonb_build_object('status', msg.status, 'attempt', msg.attempts, 'next_attempt_at', msg.next_attempt_at);
    INSERT INTO public.notification_outbox_receipts (project_id, message_key, lease_token, outcome, retry_after_seconds, result)
    VALUES (p_project, p_key, p_lease, p_outcome, p_retry_after_seconds, result);
    RETURN result;
END;
$$;

REVOKE ALL ON FUNCTION public.notification_outbox_project_denial(bigint),
    public.notification_outbox_retry_delay(integer), public.notification_outbox_enqueue(bigint, uuid, text, text, text, bigint, jsonb),
    public.notification_outbox_read(bigint, text), public.notification_outbox_claim(bigint),
    public.notification_outbox_authorize(bigint, text, uuid),
    public.notification_outbox_finish(bigint, text, uuid, text, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.notification_outbox_enqueue(bigint, uuid, text, text, text, bigint, jsonb),
    public.notification_outbox_read(bigint, text), public.notification_outbox_claim(bigint),
    public.notification_outbox_authorize(bigint, text, uuid),
    public.notification_outbox_finish(bigint, text, uuid, text, integer) TO bind_worker;
