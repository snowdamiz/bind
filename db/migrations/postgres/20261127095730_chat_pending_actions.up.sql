CREATE TABLE public.chat_pending_actions (
    project_id bigint NOT NULL,
    user_id uuid NOT NULL,
    thread_id uuid NOT NULL,
    turn_id uuid NOT NULL,
    call_index smallint NOT NULL CHECK (call_index BETWEEN 0 AND 9),
    id uuid NOT NULL DEFAULT gen_random_uuid() UNIQUE,
    kind text NOT NULL CHECK (kind IN ('save_item', 'update_item', 'create_alert')),
    target_id text COLLATE "C" NOT NULL,
    base_revision bigint CHECK (base_revision > 0),
    draft_digest text COLLATE "C" NOT NULL CHECK (draft_digest ~ '^[0-9a-f]{64}$'),
    draft json CHECK (json_typeof(draft) = 'object' AND octet_length(draft::text) <= 1048576),
    status text NOT NULL DEFAULT 'pending',
    effect_version bigint CHECK (effect_version > 0),
    expires_at timestamptz NOT NULL DEFAULT (clock_timestamp() + interval '24 hours'),
    PRIMARY KEY (project_id, user_id, thread_id, turn_id, call_index),
    FOREIGN KEY (project_id, user_id, thread_id, turn_id)
        REFERENCES public.chat_result_turns ON DELETE CASCADE,
    CHECK (CASE kind
        WHEN 'create_alert' THEN target_id ~ '^alr_[A-Za-z0-9]{4,64}$' AND base_revision IS NULL
        WHEN 'update_item' THEN target_id ~ '^itm_[A-Za-z0-9]{4,64}$' AND base_revision IS NOT NULL
        ELSE target_id ~ '^itm_[A-Za-z0-9]{4,64}$'
    END),
    CHECK (CASE status
        WHEN 'pending' THEN draft IS NOT NULL AND effect_version IS NULL
        WHEN 'applied' THEN draft IS NULL AND effect_version IS NOT NULL
        WHEN 'rejected' THEN draft IS NULL AND effect_version IS NULL
        WHEN 'expired' THEN draft IS NULL AND effect_version IS NULL
        ELSE false
    END)
);

CREATE INDEX chat_pending_actions_expiry ON public.chat_pending_actions (expires_at)
    WHERE status = 'pending';

ALTER TABLE public.chat_pending_actions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.chat_pending_actions FORCE ROW LEVEL SECURITY;
CREATE POLICY chat_action_scope ON public.chat_pending_actions TO bind_api USING (
    project_id = (SELECT public.event_visibility_project())
    AND user_id = nullif(current_setting('bind.user_id', true), '')::uuid
);

GRANT SELECT ON public.chat_pending_actions TO bind_api;
GRANT INSERT (project_id, user_id, thread_id, turn_id, call_index, kind, target_id,
    base_revision, draft_digest, draft) ON public.chat_pending_actions TO bind_api;
GRANT UPDATE (draft, status, effect_version) ON public.chat_pending_actions TO bind_api;

-- Ask removal also removes its turn and actions. Take this lock before the
-- action row so the deletion and the confirmation have a single order.
CREATE FUNCTION public.chat_action_lock_ask(p_project bigint, p_user uuid, p_thread uuid, p_turn uuid)
RETURNS boolean LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog
AS $$
    SELECT EXISTS (
        SELECT FROM public.chat_messages
        WHERE (project_id, user_id, thread_id, request_id) = (p_project, p_user, p_thread, p_turn)
          AND p_project = public.event_visibility_project()
          AND p_user = nullif(current_setting('bind.user_id', true), '')::uuid
        FOR KEY SHARE
    )
$$;

CREATE POLICY chat_action_expiry_select ON public.chat_pending_actions FOR SELECT TO CURRENT_USER
    USING (expires_at <= statement_timestamp());
CREATE POLICY chat_action_expiry_update ON public.chat_pending_actions FOR UPDATE TO CURRENT_USER
    USING (status = 'pending' AND expires_at <= statement_timestamp())
    WITH CHECK (status = 'expired' AND expires_at <= statement_timestamp());

CREATE FUNCTION public.chat_action_purge_expired(p_limit integer) RETURNS bigint
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog
AS $$
    WITH expired AS (
        SELECT id FROM public.chat_pending_actions
        WHERE status = 'pending' AND expires_at <= statement_timestamp()
        ORDER BY expires_at, id
        LIMIT greatest(0, least(coalesce(p_limit, 0), 1000))
        FOR UPDATE SKIP LOCKED
    ), cleared AS (
        UPDATE public.chat_pending_actions AS action
        SET status = 'expired', draft = NULL FROM expired
        WHERE action.id = expired.id AND action.status = 'pending'
        RETURNING 1
    )
    SELECT count(*) FROM cleared
$$;

REVOKE ALL ON FUNCTION public.chat_action_lock_ask(bigint, uuid, uuid, uuid),
    public.chat_action_purge_expired(integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.chat_action_lock_ask(bigint, uuid, uuid, uuid) TO bind_api;
GRANT EXECUTE ON FUNCTION public.chat_action_purge_expired(integer) TO bind_worker;

-- The alert HTTP path resolves project defaults. Chat confirms the exact
-- explicit channel selection displayed in the draft.
CREATE FUNCTION public.chat_action_publish_alert(
    p_project bigint, p_id text, p_policy jsonb, p_validation jsonb,
    p_user uuid, p_registry bigint, p_deletion bigint
) RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    requested text[];
    eligible integer;
BEGIN
    IF p_project IS NULL OR p_user IS NULL
        OR p_project IS DISTINCT FROM public.event_visibility_project()
        OR p_user IS DISTINCT FROM nullif(current_setting('bind.user_id', true), '')::uuid
        OR NOT public.dashboard_user_can_edit(p_project, p_user)
        OR NOT public.dashboard_lock_save_basis(p_project, p_registry, p_deletion) THEN
        RETURN 'alert_edit_denied';
    END IF;
    IF jsonb_typeof(p_policy->'channels') IS DISTINCT FROM 'array' THEN
        RETURN 'action_channel_changed';
    END IF;
    SELECT array_agg(value) INTO requested FROM jsonb_array_elements_text(p_policy->'channels');
    IF coalesce(cardinality(requested), 0) NOT BETWEEN 1 AND 16 THEN
        RETURN 'action_channel_changed';
    END IF;

    SELECT count(DISTINCT id) INTO eligible FROM (
        SELECT channel.id FROM public.alert_channels AS channel
        JOIN public.projects AS project ON project.id = channel.project_id
        JOIN public.memberships AS member
          ON (member.org_id, member.user_id) = (project.org_id, channel.member_user_id)
        JOIN public.identities AS identity ON identity.user_id = member.user_id
        WHERE channel.project_id = p_project AND channel.id = ANY(requested)
          AND channel.transport = 'email' AND NOT channel.disabled
          AND (project.access = 'org' OR member.role IN ('owner', 'admin'))
          AND identity.email_verified AND public.notification_email_valid(identity.email)
          AND lower(identity.email COLLATE "C") = channel.email
        ORDER BY channel.id, member.user_id, identity.provider, identity.subject
        FOR SHARE OF channel, member, identity
    ) AS locked;
    IF eligible <> cardinality(requested) THEN
        RETURN 'action_channel_changed';
    END IF;
    RETURN public.alert_publish_rule(p_project, p_id, NULL, p_policy, p_validation,
        p_user, p_registry, p_deletion);
END;
$$;

REVOKE ALL ON FUNCTION public.chat_action_publish_alert(bigint, text, jsonb, jsonb, uuid, bigint, bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.chat_action_publish_alert(bigint, text, jsonb, jsonb, uuid, bigint, bigint)
    TO bind_api;
