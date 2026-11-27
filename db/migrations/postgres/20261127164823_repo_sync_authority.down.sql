DROP FUNCTION public.github_lock_repo_sync_target(bigint, uuid, bigint, bigint, text, bigint, text);
DROP FUNCTION public.github_repo_sync_targets(bigint, bigint, bigint, text, bigint, text, integer);

DROP TRIGGER github_link_repo_sync_generation ON public.github_project_repositories;
DROP TRIGGER github_proof_repo_sync_generation ON public.github_installation_repositories;
DROP TRIGGER github_installation_repo_sync_generation ON public.github_installations;
DROP FUNCTION public.github_rotate_repo_sync_generation();

ALTER TABLE public.github_project_repositories DROP COLUMN repo_sync_generation;
ALTER TABLE public.github_installation_repositories DROP COLUMN repo_sync_generation;
ALTER TABLE public.github_installations DROP COLUMN repo_sync_generation;
