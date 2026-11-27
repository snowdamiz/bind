DROP FUNCTION public.drift_report_receipt(bigint, bigint, bigint, public.repo_git_sha, public.repo_git_sha, bigint);
DROP FUNCTION public.drift_report_publish(bigint, bigint, bigint, uuid, bigint, public.repo_git_sha, public.repo_git_sha,
    public.repo_git_sha, jsonb);
DROP FUNCTION public.drift_report_begin(bigint, bigint, bigint, public.repo_git_sha, public.repo_git_sha);
DROP FUNCTION public.drift_report_lock_authority(bigint, bigint);
DROP TABLE public.drift_report_pulls;
DROP TABLE public.drift_reports;
DROP FUNCTION public.drift_report_findings_valid(jsonb);
DROP FUNCTION public.drift_report_finding_valid(jsonb);
DROP FUNCTION public.drift_report_id_list(jsonb, text);
