DO $$
BEGIN
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'bind_api') THEN
        REVOKE SELECT (id), INSERT (display_name) ON public.users FROM bind_api;
        REVOKE SELECT (token_hash), DELETE ON public.sessions FROM bind_api;
        REVOKE INSERT (token_hash, user_id, authenticated_at, created_at, last_seen_at)
            ON public.sessions FROM bind_api;
        REVOKE SELECT, INSERT, UPDATE ON public.sign_in_attempts FROM bind_api;
        REVOKE SELECT ON public.audit_log FROM bind_api;
        REVOKE INSERT (actor_type, actor_id, action, target_type, target_id, client_address, user_agent, metadata)
            ON public.audit_log FROM bind_api;
    END IF;
END
$$;

DROP TABLE public.github_oauth_states;
DROP TABLE public.identities;
