DO $$
BEGIN
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'bind_api') THEN
        REVOKE SELECT, INSERT, DELETE ON public.github_oauth_states FROM bind_api;
        REVOKE INSERT (display_name) ON public.users FROM bind_api;
        REVOKE INSERT (provider, subject, user_id, email, email_verified), UPDATE (email, email_verified)
            ON public.identities FROM bind_api;
    END IF;
END
$$;
