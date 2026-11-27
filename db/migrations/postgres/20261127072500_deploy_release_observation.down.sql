DROP TRIGGER loader_purge_deleted_deploys ON public.loader_raw_project_states;
DROP FUNCTION public.loader_purge_deleted_deploys();
DROP FUNCTION public.loader_record_first_finish(integer, bigint, jsonb, jsonb, integer);
ALTER FUNCTION public.loader_record_first_finish_billing(integer, bigint, jsonb, jsonb, integer)
    RENAME TO loader_record_first_finish;
DROP TABLE public.deploys;
