DROP TRIGGER loader_purge_deleted_install_sample ON public.loader_raw_project_states;
DROP FUNCTION public.loader_purge_deleted_install_sample();
DROP FUNCTION public.loader_observe_raw_install_record(bigint, bigint, integer, bigint, text, text, text, smallint, text);
DROP FUNCTION public.loader_install_positions(integer, bigint);
