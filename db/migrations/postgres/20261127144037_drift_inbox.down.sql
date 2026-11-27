DROP FUNCTION public.drift_inbox_report(bigint, bigint, bigint, bigint, integer);
DROP FUNCTION public.drift_inbox_history(bigint, bigint, bigint, bigint);
DROP FUNCTION public.drift_inbox_page(bigint, bigint);
DROP FUNCTION public.drift_inbox_finding(jsonb, bigint);
DROP FUNCTION public.drift_inbox_reference_sample(jsonb);
DROP FUNCTION public.drift_inbox_summary(public.drift_reports, boolean);
DROP FUNCTION public.drift_inbox_epoch(bigint);
DROP INDEX public.drift_reports_inbox_history;
DROP INDEX public.drift_report_pulls_inbox;
