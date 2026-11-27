-- Provision bind_load_dispatcher separately from bind_loader. Only the
-- dispatcher receives the current generation's ClickHouse INSERT credential.
ALTER TABLE public.loader_unit_marks ADD COLUMN write_epoch bigint CHECK (write_epoch > 0);

CREATE TABLE public.loader_write_targets (
    incarnation uuid PRIMARY KEY,
    endpoint text NOT NULL UNIQUE CHECK (btrim(endpoint) <> ''),
    server_uuid uuid NOT NULL UNIQUE,
    database_name text NOT NULL CHECK (database_name COLLATE "C" ~ '^[a-zA-Z0-9_]+$'),
    replica_name text NOT NULL CHECK (replica_name COLLATE "C" ~ '^[a-zA-Z0-9_-]+$'),
    logs_path text NOT NULL CHECK (logs_path LIKE '/%'),
    events_path text NOT NULL CHECK (events_path LIKE '/%' AND events_path <> logs_path),
    reader_user text NOT NULL CHECK (reader_user COLLATE "C" ~ '^[a-zA-Z0-9_]+$'),
    writer_user text NOT NULL CHECK (writer_user COLLATE "C" ~ '^[a-zA-Z0-9_]+$' AND writer_user <> reader_user),
    ingress_generation integer NOT NULL DEFAULT 1 CHECK (ingress_generation > 0),
    qualification text CHECK (btrim(qualification) <> ''),
    frozen boolean NOT NULL DEFAULT true,
    CHECK (frozen OR qualification IS NOT NULL)
);

CREATE TABLE public.loader_write_shards (
    shard_id integer PRIMARY KEY REFERENCES public.loader_shards (shard_id),
    incarnation uuid NOT NULL REFERENCES public.loader_write_targets (incarnation)
);

CREATE TABLE public.loader_write_requests (
    shard_id integer PRIMARY KEY REFERENCES public.loader_write_shards (shard_id),
    first_ordinal bigint NOT NULL,
    epoch bigint NOT NULL,
    holder text NOT NULL,
    FOREIGN KEY (shard_id, first_ordinal) REFERENCES public.loader_units (shard_id, first_ordinal)
);

CREATE TABLE public.loader_write_attempts (
    query_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    incarnation uuid NOT NULL REFERENCES public.loader_write_targets (incarnation),
    ingress_generation integer NOT NULL CHECK (ingress_generation > 0),
    writer_user text NOT NULL,
    shard_id integer NOT NULL,
    epoch bigint NOT NULL,
    first_ordinal bigint NOT NULL,
    chunk integer NOT NULL,
    table_name text NOT NULL,
    partition_day integer NOT NULL,
    missing jsonb NOT NULL CHECK (jsonb_typeof(missing) = 'array' AND jsonb_array_length(missing) > 0),
    token text NOT NULL CHECK (token COLLATE "C" ~ '^[0-9a-f]{64}$'),
    state text NOT NULL DEFAULT 'reserved' CHECK (state IN ('reserved', 'dispatched', 'terminal')),
    evidence text,
    CHECK ((state = 'terminal') = (evidence IS NOT NULL)),
    FOREIGN KEY (shard_id, first_ordinal, chunk, table_name, partition_day)
        REFERENCES public.loader_unit_parts (shard_id, first_ordinal, chunk, table_name, partition_day)
);

CREATE UNIQUE INDEX loader_write_one_open_attempt
    ON public.loader_write_attempts (shard_id) WHERE state <> 'terminal';

CREATE TABLE public.loader_write_barriers (
    incarnation uuid REFERENCES public.loader_write_targets (incarnation),
    ingress_generation integer,
    retired_user text NOT NULL,
    evidence text NOT NULL CHECK (btrim(evidence) <> ''),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (incarnation, ingress_generation),
    UNIQUE (incarnation, retired_user)
);

-- A generation change must use the restart barrier. Reconfiguration of a
-- direct replica is a new incarnation, never an edit to an existing route.
CREATE FUNCTION public.loader_write_preserve_route() RETURNS trigger
    LANGUAGE plpgsql SET search_path = pg_catalog
AS $$
BEGIN
    IF (NEW.incarnation, NEW.endpoint, NEW.server_uuid, NEW.database_name, NEW.replica_name,
        NEW.logs_path, NEW.events_path, NEW.reader_user) IS DISTINCT FROM
       (OLD.incarnation, OLD.endpoint, OLD.server_uuid, OLD.database_name, OLD.replica_name,
        OLD.logs_path, OLD.events_path, OLD.reader_user) THEN
        RAISE EXCEPTION 'loader direct replica identity is immutable' USING ERRCODE = '55000';
    END IF;
    IF (NEW.ingress_generation, NEW.writer_user) IS DISTINCT FROM (OLD.ingress_generation, OLD.writer_user)
        AND (NOT OLD.frozen OR NOT NEW.frozen OR NEW.ingress_generation <> OLD.ingress_generation + 1
            OR NEW.writer_user = OLD.writer_user OR NOT EXISTS (
                SELECT FROM public.loader_write_barriers
                WHERE (incarnation, ingress_generation, retired_user)
                    = (OLD.incarnation, OLD.ingress_generation, OLD.writer_user))) THEN
        RAISE EXCEPTION 'loader ingress rotation requires a recorded restart barrier' USING ERRCODE = '55000';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER loader_write_preserve_route
BEFORE UPDATE ON public.loader_write_targets
FOR EACH ROW EXECUTE FUNCTION public.loader_write_preserve_route();

CREATE FUNCTION public.loader_write_next_group(p_shard integer, p_first bigint)
RETURNS TABLE(chunk integer, table_name text)
    LANGUAGE sql SET search_path = pg_catalog
AS $$
    SELECT part.chunk, part.table_name
    FROM public.loader_unit_parts AS part
    WHERE (part.shard_id, part.first_ordinal) = (p_shard, p_first)
        AND NOT EXISTS (
            SELECT FROM public.loader_unit_marks AS mark
            WHERE (mark.shard_id, mark.first_ordinal, mark.chunk, mark.table_name)
              = (part.shard_id, part.first_ordinal, part.chunk, part.table_name))
    ORDER BY part.chunk, part.table_name DESC LIMIT 1
$$;

CREATE FUNCTION public.loader_request_write(p_shard integer, p_epoch bigint, p_holder text) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    target public.loader_write_targets;
    shard public.loader_shards;
    active_first bigint;
    active_incarnation text;
BEGIN
    SELECT first_ordinal, target_incarnation INTO active_first, active_incarnation
    FROM public.loader_units WHERE shard_id = p_shard AND settled_at IS NULL;
    IF NOT FOUND OR active_incarnation IS NULL THEN
        RETURN false;
    END IF;
    SELECT t.* INTO target FROM public.loader_write_shards AS mapping
    JOIN public.loader_write_targets AS t USING (incarnation)
    WHERE mapping.shard_id = p_shard AND t.incarnation::text = active_incarnation
    FOR SHARE OF mapping, t;
    IF NOT FOUND OR target.frozen THEN
        RAISE EXCEPTION 'loader write target is missing or frozen' USING ERRCODE = '55000';
    END IF;
    shard := public.loader_lock_lease(p_shard, p_epoch);
    IF shard.lease_holder IS DISTINCT FROM p_holder THEN
        RAISE EXCEPTION 'loader write requester does not own the lease' USING ERRCODE = '55000';
    END IF;
    PERFORM public.loader_lock_prepared_unit(p_shard, p_epoch, active_first, active_incarnation);
    IF EXISTS (SELECT FROM public.loader_unit_marks
        WHERE (shard_id, first_ordinal) = (p_shard, active_first) AND write_epoch IS NULL) THEN
        RAISE EXCEPTION 'unsettled unit has a completion mark without writer authority evidence' USING ERRCODE = '55000';
    END IF;
    IF NOT EXISTS (SELECT FROM public.loader_write_next_group(p_shard, active_first))
        AND NOT EXISTS (SELECT FROM public.loader_write_attempts
            WHERE shard_id = p_shard AND state <> 'terminal') THEN
        PERFORM public.loader_check_unit_finish(p_shard, p_epoch, active_first, active_incarnation);
        RETURN true;
    END IF;
    INSERT INTO public.loader_write_requests AS request (shard_id, first_ordinal, epoch, holder)
    VALUES (p_shard, active_first, p_epoch, p_holder)
    ON CONFLICT (shard_id) DO UPDATE SET (first_ordinal, epoch, holder) =
        (excluded.first_ordinal, excluded.epoch, excluded.holder)
    WHERE (request.first_ordinal, request.epoch, request.holder)
        IS DISTINCT FROM (excluded.first_ordinal, excluded.epoch, excluded.holder);
    RETURN false;
END;
$$;

-- Target locks precede shard locks, including the lock spanning the
-- authoritative probe and reservation. The target-wide barrier takes UPDATE.
CREATE FUNCTION public.loader_write_lock(p_incarnation uuid, p_generation integer,
    p_shard integer, p_epoch bigint, p_holder text, p_first bigint)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    target public.loader_write_targets;
    shard public.loader_shards;
BEGIN
    IF current_setting('fsync') <> 'on'
        OR current_setting('synchronous_commit') NOT IN ('on', 'remote_apply') THEN
        RAISE EXCEPTION 'loader admission requires durable PostgreSQL commit' USING ERRCODE = '55000';
    END IF;
    SELECT t.* INTO target FROM public.loader_write_shards AS mapping
    JOIN public.loader_write_targets AS t USING (incarnation)
    WHERE mapping.shard_id = p_shard AND t.incarnation = p_incarnation
    FOR SHARE OF mapping, t;
    IF NOT FOUND OR target.frozen OR target.ingress_generation IS DISTINCT FROM p_generation THEN
        RAISE EXCEPTION 'loader write target or ingress generation is unavailable' USING ERRCODE = '55000';
    END IF;
    shard := public.loader_lock_lease(p_shard, p_epoch);
    IF shard.lease_holder IS DISTINCT FROM p_holder OR NOT EXISTS (
        SELECT FROM public.loader_write_requests
        WHERE (shard_id, first_ordinal, epoch, holder) = (p_shard, p_first, p_epoch, p_holder)
    ) THEN
        RAISE EXCEPTION 'loader write request is stale or missing' USING ERRCODE = '55000';
    END IF;
    PERFORM public.loader_lock_prepared_unit(p_shard, p_epoch, p_first, p_incarnation::text);
    IF EXISTS (SELECT FROM public.loader_unit_marks
        WHERE (shard_id, first_ordinal) = (p_shard, p_first) AND write_epoch IS NULL) THEN
        RAISE EXCEPTION 'unsettled unit has a completion mark without writer authority evidence' USING ERRCODE = '55000';
    END IF;
END;
$$;

CREATE FUNCTION public.loader_write_reserve(p_incarnation uuid, p_generation integer,
    p_shard integer, p_epoch bigint, p_holder text, p_first bigint,
    p_chunk integer, p_table text, p_day integer, p_missing jsonb, p_token text)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    expected jsonb;
    subset jsonb;
    ids text;
    query_id uuid;
BEGIN
    PERFORM public.loader_write_lock(p_incarnation, p_generation, p_shard, p_epoch, p_holder, p_first);
    IF NOT EXISTS (SELECT FROM public.loader_write_next_group(p_shard, p_first) AS next
        WHERE (next.chunk, next.table_name) = (p_chunk, p_table)) THEN
        RAISE EXCEPTION 'reservation is out of chunk and table order' USING ERRCODE = '55000';
    END IF;
    SELECT rec_seqs INTO STRICT expected FROM public.loader_unit_parts
    WHERE (shard_id, first_ordinal, chunk, table_name, partition_day)
        = (p_shard, p_first, p_chunk, p_table, p_day);
    SELECT jsonb_agg(seq ORDER BY position), string_agg(seq #>> '{}', ',' ORDER BY position)
    INTO subset, ids
    FROM jsonb_array_elements(expected) WITH ORDINALITY AS part(seq, position)
    WHERE p_missing ? (seq #>> '{}');
    IF subset IS NULL OR subset IS DISTINCT FROM p_missing OR p_token IS DISTINCT FROM
        encode(sha256(convert_to(format('"%s"/%s/%s/%s/%s/%s/%s',
            p_incarnation, p_shard, p_first, p_chunk, p_table, p_day, ids), 'UTF8')), 'hex') THEN
        RAISE EXCEPTION 'reservation identities or token disagree with the manifest' USING ERRCODE = '55000';
    END IF;
    INSERT INTO public.loader_write_attempts
        (incarnation, ingress_generation, writer_user, shard_id, epoch, first_ordinal,
            chunk, table_name, partition_day, missing, token)
    SELECT p_incarnation, p_generation, writer_user, p_shard, p_epoch, p_first,
        p_chunk, p_table, p_day, p_missing, p_token
    FROM public.loader_write_targets WHERE incarnation = p_incarnation
    RETURNING loader_write_attempts.query_id INTO query_id;
    RETURN query_id;
END;
$$;

-- The caller sends exactly once after receiving the successful COMMIT of
-- this transition. A recovered dispatched row carries no send authority.
CREATE FUNCTION public.loader_write_dispatch(p_incarnation uuid, p_generation integer,
    p_shard integer, p_epoch bigint, p_holder text, p_first bigint, p_query uuid)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
BEGIN
    PERFORM public.loader_write_lock(p_incarnation, p_generation, p_shard, p_epoch, p_holder, p_first);
    UPDATE public.loader_write_attempts SET state = 'dispatched'
    WHERE (query_id, incarnation, ingress_generation, shard_id, epoch, first_ordinal, state)
        = (p_query, p_incarnation, p_generation, p_shard, p_epoch, p_first, 'reserved');
    RETURN FOUND;
END;
$$;

CREATE FUNCTION public.loader_write_record_terminal(p_incarnation uuid, p_generation integer,
    p_shard integer, p_epoch bigint, p_holder text, p_first bigint, p_query uuid,
    p_state text, p_evidence text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
BEGIN
    PERFORM public.loader_write_lock(p_incarnation, p_generation, p_shard, p_epoch, p_holder, p_first);
    IF (p_state = 'reserved' AND p_evidence = 'unsent') IS NOT TRUE
        AND (p_state = 'dispatched' AND p_evidence ~
            '^(QueryFinish|ExceptionBeforeStart|ExceptionWhileProcessing):[0-9]+:[0-9]+$') IS NOT TRUE THEN
        RAISE EXCEPTION 'terminal evidence is missing or invalid' USING ERRCODE = '55000';
    END IF;
    UPDATE public.loader_write_attempts SET state = 'terminal', evidence = p_evidence
    WHERE (query_id, incarnation, ingress_generation, shard_id, first_ordinal, state)
        = (p_query, p_incarnation, p_generation, p_shard, p_first, p_state);
    IF NOT FOUND THEN
        RAISE EXCEPTION 'outstanding attempt lost its recorded target or state' USING ERRCODE = '55000';
    END IF;
END;
$$;

CREATE FUNCTION public.loader_write_mark(p_incarnation uuid, p_generation integer,
    p_shard integer, p_epoch bigint, p_holder text, p_first bigint,
    p_chunk integer, p_table text, p_observed jsonb) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
BEGIN
    PERFORM public.loader_write_lock(p_incarnation, p_generation, p_shard, p_epoch, p_holder, p_first);
    IF EXISTS (SELECT FROM public.loader_write_attempts WHERE shard_id = p_shard AND state <> 'terminal')
        OR NOT EXISTS (SELECT FROM public.loader_write_next_group(p_shard, p_first) AS next
            WHERE (next.chunk, next.table_name) = (p_chunk, p_table)) THEN
        RAISE EXCEPTION 'completion mark has an open attempt or is out of order' USING ERRCODE = '55000';
    END IF;
    PERFORM public.loader_mark_unit_chunk(p_shard, p_epoch, p_first, p_incarnation::text, p_chunk, p_table, p_observed);
    UPDATE public.loader_unit_marks SET write_epoch = p_epoch
    WHERE (shard_id, first_ordinal, chunk, table_name) = (p_shard, p_first, p_chunk, p_table);
END;
$$;

-- The schema owner calls this only after freezing the entire target, revoking
-- the old credential, stopping/restarting the same intact replica, verifying
-- old-credential rejection and synchronizing the replica. The target stays
-- frozen until the new credential and the direct route have been qualified.
CREATE FUNCTION public.loader_write_record_restart(p_incarnation uuid, p_generation integer,
    p_new_user text, p_evidence text) RETURNS void LANGUAGE plpgsql SET search_path = pg_catalog
AS $$
DECLARE
    target public.loader_write_targets;
BEGIN
    SELECT * INTO STRICT target FROM public.loader_write_targets
    WHERE incarnation = p_incarnation FOR UPDATE;
    IF NOT target.frozen OR target.ingress_generation IS DISTINCT FROM p_generation
        OR target.writer_user IS NOT DISTINCT FROM p_new_user
        OR EXISTS (SELECT FROM public.loader_write_barriers
            WHERE incarnation = p_incarnation AND retired_user = p_new_user) THEN
        RAISE EXCEPTION 'restart requires a frozen target generation and a fresh credential' USING ERRCODE = '55000';
    END IF;
    INSERT INTO public.loader_write_barriers (incarnation, ingress_generation, retired_user, evidence)
    VALUES (p_incarnation, p_generation, target.writer_user, p_evidence);
    UPDATE public.loader_write_attempts SET state = 'terminal', evidence = 'target restart: ' || p_evidence
    WHERE (incarnation, ingress_generation) = (p_incarnation, p_generation) AND state <> 'terminal';
    UPDATE public.loader_write_targets
    SET ingress_generation = p_generation + 1, writer_user = p_new_user, qualification = NULL
    WHERE incarnation = p_incarnation;
END;
$$;

REVOKE ALL ON public.loader_write_targets, public.loader_write_shards, public.loader_write_requests,
    public.loader_write_attempts, public.loader_write_barriers FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION
    public.loader_write_preserve_route(),
    public.loader_write_next_group(integer, bigint),
    public.loader_request_write(integer, bigint, text),
    public.loader_write_lock(uuid, integer, integer, bigint, text, bigint),
    public.loader_write_reserve(uuid, integer, integer, bigint, text, bigint, integer, text, integer, jsonb, text),
    public.loader_write_dispatch(uuid, integer, integer, bigint, text, bigint, uuid),
    public.loader_write_record_terminal(uuid, integer, integer, bigint, text, bigint, uuid, text, text),
    public.loader_write_mark(uuid, integer, integer, bigint, text, bigint, integer, text, jsonb),
    public.loader_write_record_restart(uuid, integer, text, text)
FROM PUBLIC;

DO $$
BEGIN
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'bind_loader') THEN
        GRANT EXECUTE ON FUNCTION public.loader_request_write(integer, bigint, text) TO bind_loader;
        REVOKE EXECUTE ON FUNCTION
            public.loader_check_unit_write(integer, bigint, bigint, text, integer, text, integer),
            public.loader_mark_unit_chunk(integer, bigint, bigint, text, integer, text, jsonb)
        FROM bind_loader;
    END IF;
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'bind_load_dispatcher') THEN
        GRANT SELECT ON public.loader_write_targets, public.loader_write_shards, public.loader_write_requests,
            public.loader_write_attempts, public.loader_unit_segments, public.loader_unit_parts,
            public.loader_unit_marks TO bind_load_dispatcher;
        GRANT SELECT (shard_id, first_ordinal, target_incarnation, settled_at, retention, original_rows, snapshot_version)
            ON public.loader_units TO bind_load_dispatcher;
        GRANT SELECT (ordinal, gateway_id, boot_id, segment_no)
            ON public.loader_segments TO bind_load_dispatcher;
        GRANT SELECT (shard_id, lease_holder, lease_epoch, lease_until)
            ON public.loader_shards TO bind_load_dispatcher;
        GRANT EXECUTE ON FUNCTION
            public.loader_write_next_group(integer, bigint),
            public.loader_write_lock(uuid, integer, integer, bigint, text, bigint),
            public.loader_write_reserve(uuid, integer, integer, bigint, text, bigint, integer, text, integer, jsonb, text),
            public.loader_write_dispatch(uuid, integer, integer, bigint, text, bigint, uuid),
            public.loader_write_record_terminal(uuid, integer, integer, bigint, text, bigint, uuid, text, text),
            public.loader_write_mark(uuid, integer, integer, bigint, text, bigint, integer, text, jsonb)
        TO bind_load_dispatcher;
    END IF;
END;
$$;
