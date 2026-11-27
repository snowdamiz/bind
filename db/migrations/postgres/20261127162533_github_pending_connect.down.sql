DROP FUNCTION public.github_finish_pending_connect(bytea, bytea, bigint, jsonb);
DROP FUNCTION public.github_claim_pending_connect(bytea, bytea);
DROP FUNCTION public.github_lock_pending_connect(bytea, bytea, boolean);
DROP FUNCTION public.github_begin_pending_connect(bigint, bytea, bytea);
DROP FUNCTION public.github_connect_session_matches(bytea, uuid);
DROP TABLE public.github_pending_connects;
