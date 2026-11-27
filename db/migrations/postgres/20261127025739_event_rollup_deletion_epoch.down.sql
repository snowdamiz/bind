DROP FUNCTION public.event_rollup_verified_epoch(bigint, bigint, text, public.event_rollup_minute);
DROP FUNCTION public.event_finish_rollup_epoch_refresh(bigint, bigint, text, public.event_rollup_minute, uuid, bigint);
DROP FUNCTION public.event_lock_rollup_deletion_epoch(bigint, bigint);
DROP TABLE public.event_rollup_verified_epochs;
