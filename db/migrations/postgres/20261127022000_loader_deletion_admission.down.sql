DO $$
BEGIN
    IF EXISTS (SELECT FROM public.deletion_requests) THEN
        RAISE EXCEPTION 'cannot remove loader admission with live deletion requests' USING ERRCODE = '55000';
    END IF;
END;
$$;

DROP TRIGGER loader_guard_install_deletions ON public.project_install_progress;
DROP FUNCTION public.loader_guard_install_deletions();
DROP FUNCTION public.loader_install_positions(integer, bigint);
ALTER FUNCTION public.loader_install_positions_before_deletions(integer, bigint) RENAME TO loader_install_positions;
GRANT EXECUTE ON FUNCTION public.loader_install_positions(integer, bigint) TO bind_loader;
DROP FUNCTION public.loader_observe_raw_install_record(bigint, bigint, integer, bigint, text, text, text, smallint, text);
ALTER FUNCTION public.loader_observe_raw_install_record_before_deletions(
    bigint, bigint, integer, bigint, text, text, text, smallint, text) RENAME TO loader_observe_raw_install_record;
GRANT EXECUTE ON FUNCTION public.loader_observe_raw_install_record(
    bigint, bigint, integer, bigint, text, text, text, smallint, text) TO bind_loader;
DROP FUNCTION public.loader_finish_unit(integer, bigint, bigint, text, jsonb);
ALTER FUNCTION public.loader_finish_unit_before_deletions(integer, bigint, bigint, text, jsonb)
    RENAME TO loader_finish_unit;
GRANT EXECUTE ON FUNCTION public.loader_finish_unit(integer, bigint, bigint, text, jsonb) TO bind_loader;

DROP VIEW public.loader_deletion_cleanup;
DROP TRIGGER loader_capture_deletion_epoch ON public.deletion_project_epochs;
DROP FUNCTION public.loader_capture_deletion_epoch();
DROP FUNCTION public.loader_capture_deletion_followups(bigint, uuid, boolean);
DROP TABLE public.loader_deletion_followups;
DROP INDEX public.loader_write_attempts_unit_idx;

DROP TRIGGER loader_guard_dispatch_deletions ON public.loader_write_attempts;
DROP FUNCTION public.loader_guard_dispatch_deletions();
DROP TRIGGER loader_guard_prepared_deletions ON public.loader_units;
DROP FUNCTION public.loader_guard_prepared_deletions();
DROP FUNCTION public.loader_record_excluded(jsonb, text, text);
DROP FUNCTION public.loader_lock_unit_deletion_mask(integer, bigint, bigint);
DROP FUNCTION public.loader_unit_deletion_mask(integer, bigint);
DROP FUNCTION public.loader_lock_deletion_project(bigint);
