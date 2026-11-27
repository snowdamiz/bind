CREATE FUNCTION public.deletion_submit_project(
    p_project bigint, p_user uuid, p_authenticated_at bigint, p_body text, p_address inet, p_user_agent text
) RETURNS TABLE (outcome text, request_id uuid, deletion_epoch bigint)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    scoped_org uuid := nullif(current_setting('bind.org_id', true), '')::uuid;
    parsed_body json;
    request_key text;
    request_uuid uuid;
    existing_kind text;
    existing_epoch bigint;
    existing_uuid uuid;
BEGIN
    IF p_project IS NULL OR p_project IS DISTINCT FROM public.event_visibility_project() THEN
        RETURN QUERY SELECT 'resource_not_found'::text, NULL::uuid, NULL::bigint;
        RETURN;
    END IF;

    PERFORM FROM public.memberships
    WHERE (org_id, user_id) = (scoped_org, p_user) AND role = 'owner'
    FOR SHARE;
    IF NOT FOUND THEN
        RETURN QUERY SELECT 'deletion_owner_required'::text, NULL::uuid, NULL::bigint;
        RETURN;
    END IF;
    IF p_authenticated_at IS NULL
        OR p_authenticated_at <= extract(epoch FROM statement_timestamp() - interval '10 minutes')
        OR p_authenticated_at > extract(epoch FROM statement_timestamp())
    THEN
        RETURN QUERY SELECT 'deletion_step_up_required'::text, NULL::uuid, NULL::bigint;
        RETURN;
    END IF;

    IF p_body IS NOT NULL AND octet_length(p_body) <= 2048 THEN
        BEGIN
            parsed_body := p_body::json;
            IF json_typeof(parsed_body) = 'object' THEN
                SELECT CASE WHEN count(*) = 1 AND max(member.key) = 'request_id'
                    THEN max(member.value #>> '{}') FILTER (WHERE json_typeof(member.value) = 'string')
                    END INTO request_key
                FROM json_each(parsed_body) AS member;
            END IF;
        EXCEPTION WHEN invalid_text_representation OR untranslatable_character THEN
            request_key := NULL;
        END;
    END IF;
    IF request_key IS NULL OR request_key COLLATE "C" !~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
        OR request_key = '00000000-0000-0000-0000-000000000000'
    THEN
        RETURN QUERY SELECT 'invalid_deletion_request'::text, NULL::uuid, NULL::bigint;
        RETURN;
    END IF;
    request_uuid := request_key::uuid;

    PERFORM FROM public.deletion_project_epochs AS authority
    WHERE (authority.project_id, authority.org_id) = (p_project, scoped_org)
    FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'deletion authority is unavailable' USING ERRCODE = '55000';
    END IF;
    SELECT entry.kind INTO existing_kind FROM public.deletion_requests AS entry
    WHERE (entry.project_id, entry.request_id) = (p_project, request_uuid);
    IF FOUND AND existing_kind <> 'project' THEN
        RETURN QUERY SELECT 'deletion_request_conflict'::text, NULL::uuid, NULL::bigint;
        RETURN;
    END IF;

    -- Serialize different request IDs too. A project needs only one tombstone.
    SELECT entry.request_id, entry.epoch INTO existing_uuid, existing_epoch
    FROM public.deletion_requests AS entry
    WHERE entry.project_id = p_project AND entry.kind = 'project'
    ORDER BY entry.epoch LIMIT 1;
    IF FOUND THEN
        RETURN QUERY SELECT 'accepted'::text, existing_uuid, existing_epoch;
        RETURN;
    END IF;

    existing_epoch := public.deletion_append_request(p_project, request_uuid, '{"kind":"project"}'::jsonb);
    INSERT INTO public.audit_log (
        org_id, project_id, actor_type, actor_id, action, target_type, target_id, client_address, user_agent, metadata
    ) VALUES (
        scoped_org, p_project, 'user', p_user::text, 'deletion.request', 'deletion_request',
        request_uuid::text, p_address, p_user_agent, jsonb_build_object('kind', 'project', 'epoch', existing_epoch::text)
    );
    RETURN QUERY SELECT 'accepted'::text, request_uuid, existing_epoch;
END;
$$;

CREATE FUNCTION public.gateway_accepts_project_keys(p_project bigint) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
AS $$
    SELECT NOT EXISTS (
        SELECT FROM public.loader_raw_project_states WHERE project_id = p_project AND deleted
    ) AND NOT EXISTS (
        SELECT FROM public.deletion_requests WHERE project_id = p_project AND kind = 'project'
    )
$$;

REVOKE ALL ON FUNCTION public.deletion_submit_project(bigint, uuid, bigint, text, inet, text),
    public.gateway_accepts_project_keys(bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.deletion_submit_project(bigint, uuid, bigint, text, inet, text) TO bind_api;
GRANT EXECUTE ON FUNCTION public.gateway_accepts_project_keys(bigint) TO bind_gateway;

CREATE POLICY ingest_keys_gateway_deletion_gate ON public.ingest_keys
    AS RESTRICTIVE FOR SELECT TO bind_gateway
    USING (public.gateway_accepts_project_keys(project_id));
