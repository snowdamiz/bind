DROP TABLE public.releases;
DROP TABLE public.services;
DROP TABLE public.repo_snapshots;
DROP TABLE public.callsites;
DROP TABLE public.repo_file_indexes;
DROP TABLE public.project_repositories;
DROP FUNCTION public.retire_exact_release();
DROP FUNCTION public.keep_repo_index_immutable();
DROP FUNCTION public.check_repo_snapshot_files();
DROP FUNCTION public.record_repo_file_index(
    bigint, bigint, public.repo_relative_path, public.repo_git_sha, bytea, integer, text, jsonb);
DROP DOMAIN public.repo_git_sha;
DROP DOMAIN public.repo_relative_path;
DROP DOMAIN public.callsite_uint64;
