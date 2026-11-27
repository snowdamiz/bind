CREATE TABLE public.repo_sync_push_cursors (
    effect_key text PRIMARY KEY,
    project_id bigint NOT NULL CHECK (project_id > 0),
    repo_id bigint NOT NULL,
    git_ref text COLLATE "C" NOT NULL,
    FOREIGN KEY (project_id, repo_id) REFERENCES public.github_project_repositories (project_id, repo_id) ON DELETE CASCADE
);
CREATE INDEX repo_sync_push_cursors_link ON public.repo_sync_push_cursors (project_id, repo_id);

CREATE FUNCTION public.repo_sync_read_push_cursor(p_context jsonb)
RETURNS TABLE (project_id bigint, git_ref text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF (p_context->'args') ? 'project_id' OR NOT public.lock_repo_sync_index_attempt(p_context) THEN
        RAISE EXCEPTION 'repo.sync push attempt no longer owns its lease' USING ERRCODE = '42501';
    END IF;
    RETURN QUERY SELECT cursor.project_id, cursor.git_ref
        FROM public.repo_sync_push_cursors AS cursor
        WHERE cursor.effect_key = p_context->>'effect_key';
END;
$$;

CREATE FUNCTION public.repo_sync_advance_push_cursor(
    p_context jsonb, p_project bigint, p_org uuid, p_installation bigint, p_repo bigint,
    p_ref text, p_epoch bigint, p_generation text
) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF (p_context->'args') ? 'project_id' THEN
        RAISE EXCEPTION 'explicit repo.sync has no push cursor' USING ERRCODE = '22023';
    END IF;
    PERFORM public.repo_sync_require_origin(
        p_context, p_project, p_org, p_installation, p_repo, p_ref, p_epoch, p_generation);
    INSERT INTO public.repo_sync_push_cursors AS cursor (effect_key, project_id, repo_id, git_ref)
        VALUES (p_context->>'effect_key', p_project, p_repo, p_ref)
    ON CONFLICT (effect_key) DO UPDATE SET (project_id, git_ref) = (excluded.project_id, excluded.git_ref)
        WHERE (cursor.project_id, cursor.git_ref) < (excluded.project_id, excluded.git_ref);
    RETURN FOUND;
END;
$$;

REVOKE ALL ON public.repo_sync_push_cursors FROM PUBLIC, bind_api, bind_worker;
REVOKE ALL ON FUNCTION public.repo_sync_read_push_cursor(jsonb),
    public.repo_sync_advance_push_cursor(jsonb, bigint, uuid, bigint, bigint, text, bigint, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.repo_sync_read_push_cursor(jsonb),
    public.repo_sync_advance_push_cursor(jsonb, bigint, uuid, bigint, bigint, text, bigint, text) TO bind_worker;
