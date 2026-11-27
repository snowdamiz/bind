DROP FUNCTION public.dashboard_mark_user_request_enqueued(bigint, uuid, uuid);
DROP FUNCTION public.dashboard_pending_user_request(bigint);
DROP FUNCTION public.dashboard_request_run(bigint, uuid);
ALTER TABLE public.dashboard_runs DROP COLUMN arrange_job_id;
