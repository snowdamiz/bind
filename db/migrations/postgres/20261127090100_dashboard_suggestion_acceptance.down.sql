DROP TRIGGER dashboard_capture_accepted_suggestion ON public.dashboard_suggestions;
DROP FUNCTION public.dashboard_capture_accepted_suggestion();
DROP FUNCTION public.dashboard_prepare_suggestion_acceptance(bigint, uuid, uuid, bigint);
