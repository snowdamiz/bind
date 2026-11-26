CREATE POLICY memberships_session_discovery ON public.memberships
    FOR SELECT USING (user_id = nullif(current_setting('bind.user_id', true), '')::uuid);
