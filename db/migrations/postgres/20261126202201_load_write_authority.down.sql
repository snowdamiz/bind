-- Preserve the drain record if this installation has ever issued a send permit.
DO $$
BEGIN
    LOCK TABLE public.loader_write_targets, public.loader_write_attempts IN ACCESS EXCLUSIVE MODE;
    IF EXISTS (SELECT FROM public.loader_write_attempts) THEN
        RAISE EXCEPTION 'loader write authority has durable attempts; preserve it for recovery';
    END IF;
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'bind_loader') THEN
        GRANT EXECUTE ON FUNCTION
            public.loader_check_unit_write(integer, bigint, bigint, text, integer, text, integer),
            public.loader_mark_unit_chunk(integer, bigint, bigint, text, integer, text, jsonb)
        TO bind_loader;
    END IF;
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'bind_load_dispatcher') THEN
        REVOKE SELECT ON public.loader_unit_segments, public.loader_unit_parts, public.loader_unit_marks
            FROM bind_load_dispatcher;
        REVOKE SELECT (shard_id, first_ordinal, target_incarnation, settled_at, retention, original_rows, snapshot_version)
            ON public.loader_units FROM bind_load_dispatcher;
        REVOKE SELECT (ordinal, gateway_id, boot_id, segment_no)
            ON public.loader_segments FROM bind_load_dispatcher;
        REVOKE SELECT (shard_id, lease_holder, lease_epoch, lease_until)
            ON public.loader_shards FROM bind_load_dispatcher;
    END IF;
END;
$$;

DROP FUNCTION public.loader_write_record_restart(uuid, integer, text, text);
DROP FUNCTION public.loader_write_mark(uuid, integer, integer, bigint, text, bigint, integer, text, jsonb);
DROP FUNCTION public.loader_write_record_terminal(uuid, integer, integer, bigint, text, bigint, uuid, text, text);
DROP FUNCTION public.loader_write_dispatch(uuid, integer, integer, bigint, text, bigint, uuid);
DROP FUNCTION public.loader_write_reserve(uuid, integer, integer, bigint, text, bigint, integer, text, integer, jsonb, text);
DROP FUNCTION public.loader_write_lock(uuid, integer, integer, bigint, text, bigint);
DROP FUNCTION public.loader_request_write(integer, bigint, text);
DROP FUNCTION public.loader_write_next_group(integer, bigint);
DROP TRIGGER loader_write_preserve_route ON public.loader_write_targets;
DROP FUNCTION public.loader_write_preserve_route();
DROP TABLE public.loader_write_barriers, public.loader_write_attempts, public.loader_write_requests,
    public.loader_write_shards, public.loader_write_targets;
ALTER TABLE public.loader_unit_marks DROP COLUMN write_epoch;
