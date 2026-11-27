CREATE TABLE public.github_pending_connects (
    project_id bigint NOT NULL,
    actor_id uuid NOT NULL REFERENCES public.users (id) ON DELETE CASCADE,
    org_id uuid NOT NULL,
    session_hash bytea NOT NULL REFERENCES public.sessions (token_hash) ON DELETE CASCADE,
    state_hash bytea NOT NULL UNIQUE CHECK (octet_length(state_hash) = 32),
    expires_at timestamptz NOT NULL,
    claimed boolean NOT NULL DEFAULT false,
    PRIMARY KEY (project_id, actor_id),
    FOREIGN KEY (project_id, org_id) REFERENCES public.projects (id, org_id) ON DELETE CASCADE
);

CREATE INDEX github_pending_connect_session ON public.github_pending_connects (session_hash);
CREATE INDEX github_pending_connect_actor ON public.github_pending_connects (actor_id);

CREATE FUNCTION public.github_connect_session_matches(p_session bytea, p_actor uuid) RETURNS boolean
LANGUAGE plpgsql VOLATILE SET search_path = pg_catalog AS $$
BEGIN
    PERFORM FROM public.sessions WHERE token_hash = p_session AND user_id = p_actor FOR SHARE;
    RETURN FOUND;
END;
$$;

CREATE FUNCTION public.github_begin_pending_connect(p_project bigint, p_session bytea, p_state bytea)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
    actor uuid := nullif(current_setting('bind.user_id', true), '')::uuid;
    org uuid;
BEGIN
    IF octet_length(p_state) IS DISTINCT FROM 32 OR NOT public.github_connect_session_matches(p_session, actor) THEN
        RETURN false;
    END IF;
    org := public.github_lock_project_manager(p_project);
    IF org IS NULL THEN RETURN false; END IF;

    INSERT INTO public.github_pending_connects (project_id, actor_id, org_id, session_hash, state_hash, expires_at)
    VALUES (p_project, actor, org, p_session, p_state, clock_timestamp() + interval '10 minutes')
    ON CONFLICT (project_id, actor_id) DO UPDATE
        SET session_hash = EXCLUDED.session_hash, state_hash = EXCLUDED.state_hash,
            expires_at = EXCLUDED.expires_at, claimed = false;
    RETURN true;
END;
$$;

-- Resolve scope from the stored state and its exact session. Acquire manager
-- locks before taking or deleting a pending row, as on admission.
CREATE FUNCTION public.github_lock_pending_connect(p_session bytea, p_state bytea, p_claimed boolean)
RETURNS public.github_pending_connects LANGUAGE plpgsql VOLATILE SET search_path = pg_catalog AS $$
DECLARE
    request public.github_pending_connects;
    actor uuid := nullif(current_setting('bind.user_id', true), '')::uuid;
BEGIN
    IF octet_length(p_state) IS DISTINCT FROM 32 OR NOT public.github_connect_session_matches(p_session, actor) THEN
        RETURN NULL;
    END IF;
    SELECT * INTO request FROM public.github_pending_connects AS pending
    WHERE (pending.state_hash, pending.session_hash, pending.actor_id, pending.claimed) =
          (p_state, p_session, actor, p_claimed)
        AND pending.expires_at > clock_timestamp();
    IF NOT FOUND THEN RETURN NULL; END IF;
    PERFORM set_config('bind.org_id', request.org_id::text, true),
            set_config('bind.project_id', request.project_id::text, true);
    IF public.github_lock_project_manager(request.project_id) IS DISTINCT FROM request.org_id THEN
        RETURN NULL;
    END IF;
    RETURN request;
END;
$$;

CREATE FUNCTION public.github_claim_pending_connect(p_session bytea, p_state bytea)
RETURNS TABLE (project_id bigint, org_id uuid)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
    request public.github_pending_connects := public.github_lock_pending_connect(p_session, p_state, false);
BEGIN
    IF request.state_hash IS NULL THEN RETURN; END IF;
    RETURN QUERY
        UPDATE public.github_pending_connects AS pending SET claimed = true
        WHERE pending.state_hash = p_state AND pending.session_hash = p_session
            AND NOT pending.claimed AND pending.expires_at > clock_timestamp()
        RETURNING pending.project_id, pending.org_id;
END;
$$;

CREATE FUNCTION public.github_finish_pending_connect(p_session bytea, p_state bytea,
    p_installation bigint, p_repositories jsonb)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
    request public.github_pending_connects := public.github_lock_pending_connect(p_session, p_state, true);
BEGIN
    IF request.state_hash IS NULL THEN RETURN false; END IF;
    DELETE FROM public.github_pending_connects AS pending
    WHERE pending.state_hash = p_state AND pending.session_hash = p_session
        AND pending.claimed AND pending.expires_at > clock_timestamp();
    IF NOT FOUND THEN RETURN false; END IF;
    RETURN public.github_record_verified_installation(request.project_id, p_installation, p_repositories);
END;
$$;

REVOKE ALL ON public.github_pending_connects FROM PUBLIC;
REVOKE ALL ON FUNCTION public.github_connect_session_matches(bytea, uuid),
    public.github_lock_pending_connect(bytea, bytea, boolean),
    public.github_begin_pending_connect(bigint, bytea, bytea),
    public.github_claim_pending_connect(bytea, bytea),
    public.github_finish_pending_connect(bytea, bytea, bigint, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.github_begin_pending_connect(bigint, bytea, bytea),
    public.github_claim_pending_connect(bytea, bytea),
    public.github_finish_pending_connect(bytea, bytea, bigint, jsonb) TO bind_api;
