DROP TRIGGER repo_sync_published_snapshot ON public.repo_snapshots;
DROP FUNCTION public.repo_sync_require_published_snapshot();
DROP FUNCTION public.repo_sync_publish_manifest(jsonb, bigint, public.repo_git_sha, text, text, jsonb);
GRANT EXECUTE ON FUNCTION public.repo_sync_accept_manifest(bigint, public.repo_git_sha, text, text, bigint[])
    TO bind_worker;
