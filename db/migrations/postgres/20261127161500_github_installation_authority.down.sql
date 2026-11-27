DROP FUNCTION public.github_worker_tracks_branch(bigint, bigint, bigint, text);
DROP FUNCTION public.github_webhook_tracks_branch(bigint, bigint, text);
DROP FUNCTION public.github_tracked_projects(bigint, bigint, text);
DROP FUNCTION public.github_observe_repository(bigint, bigint, boolean);
DROP FUNCTION public.github_observe_installation(bigint, text);
DROP FUNCTION public.github_unlink_repository(bigint, bigint);
DROP FUNCTION public.github_link_repository(bigint, bigint, bigint, text[]);
DROP FUNCTION public.github_verified_repositories(bigint, bigint);
DROP FUNCTION public.github_record_verified_installation(bigint, bigint, jsonb);
DROP FUNCTION public.github_lock_project_manager(bigint);
DROP FUNCTION public.github_project_is_live(bigint, uuid);
DROP TRIGGER github_tombstone_organization ON public.organizations;
DROP FUNCTION public.github_tombstone_organization();
DROP TABLE public.github_project_repositories, public.github_installation_repositories,
    public.github_removed_repositories, public.github_installations, public.github_organization_tombstones;
ALTER TABLE public.projects DROP CONSTRAINT github_project_org_key;
DROP DOMAIN public.github_branch_ref;
