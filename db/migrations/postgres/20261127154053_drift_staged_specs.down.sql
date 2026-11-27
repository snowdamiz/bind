DROP FUNCTION public.drift_staged_close(bigint, bigint, bigint, bigint, bigint, public.repo_git_sha, public.repo_git_sha, bigint);
DROP FUNCTION public.drift_staged_landing(bigint, bigint, bigint, text, public.repo_git_sha, integer,
    public.repo_relative_path, public.repo_git_sha, public.callsite_uint64, public.callsite_uint64);
DROP FUNCTION public.drift_stage_spec(bigint, bigint, bigint, text, bigint, bigint, public.repo_git_sha, public.repo_git_sha,
    integer, public.repo_relative_path, public.repo_git_sha, public.callsite_uint64, public.callsite_uint64, text);
DROP FUNCTION public.drift_staged_scope(bigint, bigint, bigint, text);
DROP FUNCTION public.drift_staged_matches(jsonb, public.callsites);
DROP FUNCTION public.drift_staged_literal_parts(jsonb);
DROP FUNCTION public.drift_staged_expired(bigint, bigint, bigint, bigint);
DROP FUNCTION public.drift_staged_current_reports(bigint, bigint, bigint);
DROP FUNCTION public.drift_staged_index_site(bigint, bigint, public.repo_git_sha, integer, public.repo_relative_path,
    public.repo_git_sha, public.callsite_uint64, public.callsite_uint64);
DROP FUNCTION public.drift_staged_repo(bigint, bigint, bigint);
DROP TABLE public.drift_staged_spec_closures, public.drift_staged_specs;
