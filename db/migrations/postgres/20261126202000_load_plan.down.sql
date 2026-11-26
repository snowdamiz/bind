DROP FUNCTION public.loader_settle_unit(integer, bigint, bigint, text);
DROP FUNCTION public.loader_check_unit_finish(integer, bigint, bigint, text);
DROP FUNCTION public.loader_mark_unit_chunk(integer, bigint, bigint, text, integer, text, jsonb);
DROP FUNCTION public.loader_check_unit_write(integer, bigint, bigint, text, integer, text, integer);
DROP FUNCTION public.loader_lock_prepared_unit(integer, bigint, bigint, text);
DROP FUNCTION public.loader_prepare_unit(integer, bigint, bigint, text, jsonb, jsonb);
DROP FUNCTION public.loader_select_unit_batches(integer, bigint, bigint, jsonb);
DROP FUNCTION public.loader_lock_unit(integer, bigint, bigint);
DROP FUNCTION public.loader_pin_unit(integer, bigint, bigint, jsonb, jsonb);
DROP TABLE public.loader_unit_marks, public.loader_unit_parts, public.batches_seen,
    public.loader_unit_segments, public.loader_units;
