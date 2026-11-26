DO $$
BEGIN
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'bind_api') THEN
        GRANT SELECT, INSERT, DELETE ON public.github_oauth_states TO bind_api;
        GRANT INSERT (display_name) ON public.users TO bind_api;
        GRANT INSERT (provider, subject, user_id, email, email_verified), UPDATE (email, email_verified)
            ON public.identities TO bind_api;
    END IF;
END
$$;
