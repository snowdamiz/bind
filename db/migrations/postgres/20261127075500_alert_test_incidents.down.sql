DROP FUNCTION public.alert_prune_incident_history(bigint);
ALTER FUNCTION public.alert_prune_live_incident_history(bigint) RENAME TO alert_prune_incident_history;
GRANT EXECUTE ON FUNCTION public.alert_prune_incident_history(bigint) TO bind_worker;
DROP FUNCTION public.alert_fire_test_incident(bigint, text, bigint, uuid, uuid);
DROP VIEW public.alert_incident_event_history;
DROP VIEW public.alert_incident_history;
DROP TABLE public.alert_test_incidents;
