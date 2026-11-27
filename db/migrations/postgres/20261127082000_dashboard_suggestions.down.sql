DROP FUNCTION public.dashboard_read_suppressions(bigint);
DROP FUNCTION public.dashboard_accept_suggestion(bigint, uuid, uuid, bigint, bigint, bigint, jsonb, jsonb);
DROP FUNCTION public.dashboard_dismiss_suggestion(bigint, uuid, uuid);
DROP FUNCTION public.dashboard_read_suggestions(bigint, uuid);
DROP FUNCTION public.dashboard_stage_suggestions(bigint, uuid, uuid, jsonb);
DROP TABLE public.dashboard_suppressions;
DROP TABLE public.dashboard_suggestions;
DROP FUNCTION public.dashboard_check_offer_finished();
