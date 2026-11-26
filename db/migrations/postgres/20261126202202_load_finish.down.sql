DROP FUNCTION public.loader_finish_unit(integer, bigint, bigint, text, jsonb);
DROP FUNCTION public.loader_record_first_finish(integer, bigint, jsonb, jsonb, integer);
DROP FUNCTION public.loader_mark_segment_loaded(integer, bigint, bigint, bigint, boolean);

ALTER FUNCTION public.loader_mark_segment_loaded_internal(integer, bigint, bigint, bigint, boolean)
    RENAME TO loader_mark_segment_loaded;

DO $$
BEGIN
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'bind_loader') THEN
        GRANT EXECUTE ON FUNCTION
            public.loader_mark_segment_loaded(integer, bigint, bigint, bigint, boolean),
            public.loader_settle_unit(integer, bigint, bigint, text) TO bind_loader;
    END IF;
END;
$$;

DROP TABLE public.usage_ledger, public.loader_segment_trailers;
ALTER TABLE public.loader_units DROP COLUMN first_finished_at, DROP COLUMN log_rows, DROP COLUMN event_rows;
