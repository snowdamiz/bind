CREATE FUNCTION public.notification_email_valid(p_email text) RETURNS boolean
LANGUAGE sql IMMUTABLE STRICT SET search_path = pg_catalog
AS $$
    SELECT octet_length(p_email) <= 254
        AND p_email COLLATE "C" ~ '^[A-Za-z0-9.!#$%&''*+/=?^_`{|}~-]+@[A-Za-z0-9.-]+$'
$$;

CREATE TABLE public.alert_channels (
    project_id bigint NOT NULL REFERENCES public.projects ON DELETE CASCADE,
    id text COLLATE "C" NOT NULL CHECK (id ~ '^chn_[A-Za-z0-9]{1,64}$'),
    transport text NOT NULL CHECK (transport IN ('email', 'slack', 'webhook')),
    email text COLLATE "C" CHECK (public.notification_email_valid(email)),
    member_user_id uuid,
    disabled boolean NOT NULL DEFAULT false,
    -- Reserved for ChaCha20-Poly1305 sealed material from the transport setup flows.
    destination_ciphertext bytea CHECK (octet_length(destination_ciphertext) > 28),
    signing_key_ciphertext bytea CHECK (octet_length(signing_key_ciphertext) > 28),
    PRIMARY KEY (project_id, id),
    CHECK ((transport = 'email') = (email IS NOT NULL)),
    CHECK (member_user_id IS NULL OR transport = 'email'),
    CHECK (transport <> 'email' OR destination_ciphertext IS NULL),
    CHECK (
        CASE WHEN transport = 'webhook' THEN
            (destination_ciphertext IS NULL) = (signing_key_ciphertext IS NULL)
        ELSE signing_key_ciphertext IS NULL END
    )
);

CREATE TABLE public.alert_channel_defaults (
    project_id bigint NOT NULL,
    severity text COLLATE "C" NOT NULL CHECK (severity IN ('info', 'warning', 'critical')),
    channel_id text COLLATE "C" NOT NULL,
    PRIMARY KEY (project_id, severity, channel_id),
    FOREIGN KEY (project_id, channel_id) REFERENCES public.alert_channels ON DELETE CASCADE
);

ALTER TABLE public.alert_channels ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.alert_channels FORCE ROW LEVEL SECURITY;
CREATE POLICY project_scope ON public.alert_channels
    USING (project_id = (SELECT public.event_visibility_project()));

ALTER TABLE public.alert_channel_defaults ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.alert_channel_defaults FORCE ROW LEVEL SECURITY;
CREATE POLICY project_scope ON public.alert_channel_defaults
    USING (project_id = (SELECT public.event_visibility_project()));

CREATE FUNCTION public.notification_channel_actor_denial(p_project bigint, p_manage boolean)
RETURNS text LANGUAGE plpgsql SET search_path = pg_catalog
AS $$
BEGIN
    IF p_project IS NULL OR p_project IS DISTINCT FROM public.event_visibility_project() THEN
        RETURN 'scope_denied';
    END IF;
    PERFORM FROM public.projects AS project
    JOIN public.memberships AS member ON member.org_id = project.org_id
    WHERE project.id = p_project
      AND member.user_id = nullif(current_setting('bind.user_id', true), '')::uuid
      AND (member.role IN ('owner', 'admin') OR (NOT p_manage AND project.access = 'org'))
    FOR SHARE OF project, member;
    IF NOT FOUND THEN
        RETURN 'channel_access_denied';
    END IF;
    RETURN public.notification_outbox_project_denial(p_project);
END;
$$;

CREATE FUNCTION public.notification_channel_member_email(p_project bigint, p_user uuid, p_email text)
RETURNS text LANGUAGE sql STABLE SET search_path = pg_catalog
AS $$
    SELECT identity.email
    FROM public.projects AS project
    JOIN public.memberships AS member ON member.org_id = project.org_id
    JOIN public.identities AS identity ON identity.user_id = member.user_id
    WHERE project.id = p_project AND member.user_id = p_user
      AND (project.access = 'org' OR member.role IN ('owner', 'admin'))
      AND identity.email_verified AND public.notification_email_valid(identity.email)
      AND (p_email IS NULL OR lower(identity.email COLLATE "C") = p_email)
    ORDER BY identity.provider COLLATE "C", identity.subject COLLATE "C" LIMIT 1
$$;

CREATE FUNCTION public.notification_channel_routes(p_project bigint, p_ids text[])
RETURNS TABLE(channel_id text, transport text, status text, recipient text)
LANGUAGE sql STABLE SET search_path = pg_catalog
AS $$
    SELECT channel.id, channel.transport,
           CASE WHEN channel.disabled THEN 'disabled'
                WHEN channel.transport <> 'email' THEN 'setup_required'
                WHEN channel.member_user_id IS NULL THEN 'confirmation_required'
                WHEN contact.email IS NULL THEN 'recipient_unavailable'
                ELSE 'active' END,
           contact.email
    FROM public.alert_channels AS channel
    CROSS JOIN LATERAL (
        SELECT CASE WHEN NOT channel.disabled AND channel.member_user_id IS NOT NULL THEN
            public.notification_channel_member_email(p_project, channel.member_user_id, channel.email)
        END
    ) AS contact(email)
    WHERE channel.project_id = p_project AND (p_ids IS NULL OR channel.id = ANY(p_ids))
$$;

CREATE FUNCTION public.notification_channel_owner_routes(p_project bigint)
RETURNS TABLE(channel_id text, recipient text)
LANGUAGE sql STABLE SET search_path = pg_catalog
AS $$
    SELECT 'chn_owner_' || encode(sha256(convert_to(
               jsonb_build_array(project.id, member.user_id)::text, 'UTF8')), 'hex'),
           public.notification_channel_member_email(project.id, member.user_id, NULL)
    FROM public.projects AS project
    JOIN public.memberships AS member ON member.org_id = project.org_id
    WHERE project.id = p_project AND member.role = 'owner'
$$;

CREATE FUNCTION public.notification_channel_audit(p_project bigint, p_action text, p_id text, p_metadata jsonb)
RETURNS void LANGUAGE sql SET search_path = pg_catalog
AS $$
    INSERT INTO public.audit_log (org_id, project_id, actor_type, actor_id, action, target_type, target_id, metadata)
    SELECT project.org_id, p_project, 'user', current_setting('bind.user_id'), 'notification_channel.' || p_action,
           'notification_channel', p_id, p_metadata
    FROM public.projects AS project WHERE project.id = p_project
$$;

CREATE FUNCTION public.notification_channel_list(p_project bigint) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    denial text := public.notification_channel_actor_denial(p_project, false);
    channels jsonb;
BEGIN
    IF denial IS NOT NULL THEN
        RETURN jsonb_build_object('status', denial);
    END IF;

    SELECT coalesce(jsonb_agg(jsonb_build_object(
        'channel_id', route.channel_id, 'transport', route.transport, 'status', route.status,
        'default_for', ARRAY(SELECT severity FROM public.alert_channel_defaults
                             WHERE project_id = p_project AND channel_id = route.channel_id ORDER BY severity)
    ) ORDER BY route.channel_id COLLATE "C"), '[]'::jsonb) INTO channels
    FROM public.notification_channel_routes(p_project, NULL) AS route;
    RETURN jsonb_build_object('status', 'listed', 'channels', channels);
END;
$$;

CREATE FUNCTION public.notification_channel_create(p_project bigint, p_id text, p_transport text, p_email text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    denial text := public.notification_channel_actor_denial(p_project, true);
    canonical_email text := lower(p_email COLLATE "C");
    recipient_user uuid;
    channel_status text;
    result text;
BEGIN
    IF denial IS NOT NULL THEN
        RETURN jsonb_build_object('status', denial);
    END IF;
    IF p_id IS NULL OR p_id COLLATE "C" !~ '^chn_[A-Za-z0-9]{1,64}$'
        OR p_transport IS NULL OR p_transport NOT IN ('email', 'slack', 'webhook')
        OR (p_transport = 'email' AND NOT coalesce(public.notification_email_valid(p_email), false))
        OR (p_transport <> 'email' AND p_email IS NOT NULL) THEN
        RETURN jsonb_build_object('status', 'invalid_channel');
    END IF;

    IF p_transport = 'email' THEN
        -- The mailbox must identify one verified account with access to this project.
        SELECT (array_agg(DISTINCT identity.user_id))[1] INTO recipient_user
        FROM public.identities AS identity
        JOIN public.projects AS project ON project.id = p_project
        JOIN public.memberships AS member ON (member.org_id, member.user_id) = (project.org_id, identity.user_id)
        WHERE identity.email_verified AND lower(identity.email COLLATE "C") = canonical_email
          AND (project.access = 'org' OR member.role IN ('owner', 'admin'))
        HAVING count(DISTINCT identity.user_id) = 1;
    END IF;

    INSERT INTO public.alert_channels (project_id, id, transport, email, member_user_id)
    VALUES (p_project, p_id, p_transport, canonical_email, recipient_user)
    ON CONFLICT (project_id, id) DO NOTHING;
    IF FOUND THEN
        result := 'created';
        PERFORM public.notification_channel_audit(p_project, 'create', p_id,
                                                  jsonb_build_object('transport', p_transport));
    ELSIF EXISTS (
        SELECT FROM public.alert_channels
        WHERE (project_id, id, transport) = (p_project, p_id, p_transport)
          AND email IS NOT DISTINCT FROM canonical_email
    ) THEN
        result := 'duplicate';
    ELSE
        RETURN jsonb_build_object('status', 'channel_conflict');
    END IF;

    SELECT route.status INTO channel_status
    FROM public.notification_channel_routes(p_project, ARRAY[p_id]) AS route;
    RETURN jsonb_build_object('status', result, 'channel_id', p_id, 'transport', p_transport,
                              'channel_status', channel_status);
END;
$$;

CREATE FUNCTION public.notification_channel_set_enabled(p_project bigint, p_id text, p_enabled boolean)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    denial text := public.notification_channel_actor_denial(p_project, true);
    channel_status text;
    changed boolean;
BEGIN
    IF denial IS NOT NULL THEN
        RETURN jsonb_build_object('status', denial);
    END IF;
    IF p_enabled IS NULL THEN
        RETURN jsonb_build_object('status', 'invalid_channel');
    END IF;

    UPDATE public.alert_channels SET disabled = NOT p_enabled
    WHERE (project_id, id) = (p_project, p_id) AND disabled = p_enabled;
    changed := FOUND;
    SELECT route.status INTO channel_status
    FROM public.notification_channel_routes(p_project, ARRAY[p_id]) AS route;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('status', 'not_found');
    END IF;
    IF changed THEN
        PERFORM public.notification_channel_audit(p_project, CASE WHEN p_enabled THEN 'enable' ELSE 'disable' END,
                                                  p_id, '{}'::jsonb);
    END IF;
    RETURN jsonb_build_object('status', 'updated', 'channel_id', p_id, 'channel_status', channel_status);
END;
$$;

CREATE FUNCTION public.notification_channel_set_defaults(p_project bigint, p_severity text, p_ids jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    denial text := public.notification_channel_actor_denial(p_project, true);
    ids text[];
BEGIN
    IF denial IS NOT NULL THEN
        RETURN jsonb_build_object('status', denial);
    END IF;
    IF p_severity IS NULL OR p_severity NOT IN ('info', 'warning', 'critical')
        OR jsonb_typeof(p_ids) IS DISTINCT FROM 'array' THEN
        RETURN jsonb_build_object('status', 'invalid_selection');
    END IF;
    IF EXISTS (SELECT FROM jsonb_array_elements(p_ids) AS entry WHERE jsonb_typeof(entry) <> 'string') THEN
        RETURN jsonb_build_object('status', 'invalid_selection');
    END IF;
    ids := ARRAY(SELECT DISTINCT id COLLATE "C" FROM jsonb_array_elements_text(p_ids) AS requested(id) ORDER BY 1);
    IF EXISTS (
        SELECT FROM unnest(ids) AS requested(id)
        WHERE NOT EXISTS (
            SELECT FROM public.alert_channels
            WHERE alert_channels.project_id = p_project AND alert_channels.id = requested.id
        )
    ) THEN
        RETURN jsonb_build_object('status', 'not_found');
    END IF;

    PERFORM pg_advisory_xact_lock(hashtextextended(p_project::text || ':' || p_severity, 461025773));
    IF ids IS DISTINCT FROM ARRAY(SELECT channel_id FROM public.alert_channel_defaults
                                  WHERE project_id = p_project AND severity = p_severity ORDER BY channel_id) THEN
        DELETE FROM public.alert_channel_defaults WHERE project_id = p_project AND severity = p_severity;
        INSERT INTO public.alert_channel_defaults (project_id, severity, channel_id)
        SELECT p_project, p_severity, id FROM unnest(ids) AS requested(id);
        PERFORM public.notification_channel_audit(p_project, 'defaults', NULL,
                                                  jsonb_build_object('severity', p_severity, 'channel_ids', ids));
    END IF;
    RETURN jsonb_build_object('status', 'updated');
END;
$$;

CREATE FUNCTION public.notification_channel_select(p_project bigint, p_severity text, p_ids jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    denial text := public.notification_outbox_project_denial(p_project);
    ids text[];
    targets jsonb;
BEGIN
    IF denial IS NOT NULL THEN
        RETURN jsonb_build_object('status', denial);
    END IF;
    IF p_severity IS NULL OR p_severity NOT IN ('info', 'warning', 'critical')
        OR jsonb_typeof(p_ids) IS DISTINCT FROM 'array' THEN
        RETURN jsonb_build_object('status', 'invalid_selection');
    END IF;
    IF EXISTS (SELECT FROM jsonb_array_elements(p_ids) AS entry WHERE jsonb_typeof(entry) <> 'string') THEN
        RETURN jsonb_build_object('status', 'invalid_selection');
    END IF;

    ids := ARRAY(SELECT jsonb_array_elements_text(p_ids));
    IF cardinality(ids) = 0 THEN
        ids := ARRAY(SELECT channel_id FROM public.alert_channel_defaults
                     WHERE project_id = p_project AND severity = p_severity);
    END IF;

    IF cardinality(ids) > 0 THEN
        SELECT jsonb_agg(jsonb_build_object('channel_id', route.channel_id, 'transport', route.transport)
                         ORDER BY route.channel_id COLLATE "C") INTO targets
        FROM public.notification_channel_routes(p_project, ids) AS route WHERE route.status = 'active';
    ELSE
        SELECT jsonb_agg(jsonb_build_object('channel_id', owner.channel_id, 'transport', 'email')
                         ORDER BY owner.channel_id COLLATE "C") INTO targets
        FROM (
            SELECT DISTINCT ON (lower(route.recipient COLLATE "C")) route.channel_id
            FROM public.notification_channel_owner_routes(p_project) AS route
            WHERE route.recipient IS NOT NULL
            ORDER BY lower(route.recipient COLLATE "C"), route.channel_id COLLATE "C"
        ) AS owner;
    END IF;
    RETURN jsonb_build_object('status', 'selected', 'targets', coalesce(targets, '[]'::jsonb));
END;
$$;

CREATE FUNCTION public.notification_channel_lookup(p_project bigint, p_id text, p_transport text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    denial text := public.notification_outbox_project_denial(p_project);
    channel record;
BEGIN
    IF denial IS NOT NULL THEN
        RETURN jsonb_build_object('status', denial);
    END IF;

    IF p_id COLLATE "C" ~ '^chn_owner_[0-9a-f]{64}$' THEN
        SELECT 'email'::text AS transport,
               CASE WHEN route.recipient IS NULL THEN 'recipient_unavailable' ELSE 'active' END AS status,
               route.recipient INTO channel
        FROM public.notification_channel_owner_routes(p_project) AS route WHERE route.channel_id = p_id;
    ELSE
        SELECT route.transport, route.status, route.recipient INTO channel
        FROM public.notification_channel_routes(p_project, ARRAY[p_id]) AS route WHERE route.channel_id = p_id;
    END IF;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('status', 'not_found');
    END IF;
    IF channel.transport IS DISTINCT FROM p_transport THEN
        RETURN jsonb_build_object('status', 'channel_transport_conflict');
    END IF;
    IF channel.status <> 'active' THEN
        RETURN jsonb_build_object('status', channel.status);
    END IF;
    RETURN jsonb_build_object('status', 'active', 'recipient', channel.recipient);
END;
$$;

REVOKE ALL ON public.alert_channels, public.alert_channel_defaults FROM PUBLIC, bind_api, bind_worker;
REVOKE ALL ON FUNCTION public.notification_email_valid(text),
    public.notification_channel_actor_denial(bigint, boolean),
    public.notification_channel_member_email(bigint, uuid, text),
    public.notification_channel_routes(bigint, text[]),
    public.notification_channel_owner_routes(bigint),
    public.notification_channel_audit(bigint, text, text, jsonb),
    public.notification_channel_list(bigint),
    public.notification_channel_create(bigint, text, text, text),
    public.notification_channel_set_enabled(bigint, text, boolean),
    public.notification_channel_set_defaults(bigint, text, jsonb),
    public.notification_channel_select(bigint, text, jsonb),
    public.notification_channel_lookup(bigint, text, text)
    FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.notification_channel_list(bigint),
    public.notification_channel_create(bigint, text, text, text),
    public.notification_channel_set_enabled(bigint, text, boolean),
    public.notification_channel_set_defaults(bigint, text, jsonb) TO bind_api;
GRANT EXECUTE ON FUNCTION public.notification_channel_select(bigint, text, jsonb),
    public.notification_channel_lookup(bigint, text, text) TO bind_worker;
