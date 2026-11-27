DROP VIEW public.llm_daily_usage;
DROP VIEW public.llm_call_details;
DROP FUNCTION public.llm_finalize(bigint, uuid, integer, text, bigint, text, integer,
    integer, integer, integer, integer, integer, text);
DROP FUNCTION public.llm_reserve(bigint, uuid, integer, text, text, text, integer, bigint);
DROP FUNCTION public.llm_require_project(bigint);
DROP FUNCTION public.llm_lock_meter();
DROP TABLE public.llm_purpose_limits;
DROP TABLE public.llm_project_limits;
DROP TABLE public.llm_controls;
DROP TABLE public.llm_calls;
DROP FUNCTION public.llm_preserve_purged_spend();
DROP TABLE public.llm_purged_spend;
