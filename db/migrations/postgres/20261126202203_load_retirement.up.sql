-- One coordination row for the spool. Supply qualification for the store and
-- the recovery range independently. The migration enables neither.
CREATE TABLE public.loader_retirement_control (
    singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
    store_id text CHECK (btrim(store_id) <> ''),
    store_qualification text CHECK (btrim(store_qualification) <> ''),
    recovery_qualification text CHECK (btrim(recovery_qualification) <> ''),
    restore_id text CHECK (btrim(restore_id) <> ''),
    replay_from bigint CHECK (replay_from > 0),
    CHECK ((restore_id IS NULL) = (replay_from IS NULL))
);
INSERT INTO public.loader_retirement_control DEFAULT VALUES;

CREATE TABLE public.loader_slot_retirements (
    ordinal bigint PRIMARY KEY REFERENCES public.loader_unit_segments (ordinal),
    attempt text NOT NULL UNIQUE CHECK (attempt COLLATE "C" ~ '^[0-9a-f]{64}$'),
    store_id text NOT NULL,
    target_incarnation text NOT NULL,
    wire_sha256 text NOT NULL,
    write_id text NOT NULL CHECK (write_id COLLATE "C" ~ '^[A-Za-z0-9._~-]{1,128}$'),
    etag text NOT NULL,
    admitted_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    retired boolean,
    terminal_evidence text,
    CHECK ((retired IS NULL) = (terminal_evidence IS NULL))
);

CREATE TABLE public.loader_quarantine_receipts (
    ordinal bigint REFERENCES public.loader_segments (ordinal),
    -- -1 represents the entire compressed source object.
    record_index integer CHECK (record_index BETWEEN -1 AND 16777215),
    store_id text NOT NULL,
    wire_sha256 text NOT NULL CHECK (wire_sha256 COLLATE "C" ~ '^[0-9a-f]{64}$'),
    kind text NOT NULL CHECK (kind IN ('compression', 'decode', 'insert')),
    object_key text NOT NULL CHECK (btrim(object_key) <> ''),
    body_sha256 text NOT NULL CHECK (body_sha256 COLLATE "C" ~ '^[0-9a-f]{64}$'),
    evidence_ref text NOT NULL CHECK (btrim(evidence_ref) <> ''),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (ordinal, record_index),
    CHECK ((kind = 'compression') = (record_index = -1)),
    CHECK (record_index >= 0 OR body_sha256 = wire_sha256)
);

CREATE FUNCTION public.loader_retirement_require_durable() RETURNS void
    LANGUAGE plpgsql SET search_path = pg_catalog AS $$
BEGIN
    IF current_setting('fsync') <> 'on'
        OR current_setting('synchronous_commit') NOT IN ('on', 'remote_apply') THEN
        RAISE EXCEPTION 'retirement coordination requires durable PostgreSQL commit' USING ERRCODE = '55000';
    END IF;
    IF current_setting('transaction_isolation') <> 'read committed' THEN
        RAISE EXCEPTION 'retirement coordination requires read committed isolation' USING ERRCODE = '55000';
    END IF;
END;
$$;

CREATE FUNCTION public.loader_retirement_candidates(p_store text, p_shard integer, p_epoch bigint,
    p_holder text, p_after bigint, p_limit integer)
RETURNS TABLE (ordinal bigint, gateway_id text, boot_id text, segment_no bigint, first_ordinal bigint,
    target_incarnation text, wire_sha256 text, original_rows integer, flush_ns bigint, closed boolean)
    LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog AS $$
    SELECT claim.ordinal, claim.gateway_id, claim.boot_id, claim.segment_no, member.first_ordinal,
        unit.target_incarnation, member.wire_sha256, member.original_rows, member.flush_ns, member.closed
    FROM public.loader_retirement_control AS control
    JOIN public.loader_shards AS shard ON shard.shard_id = p_shard
    JOIN public.loader_segments AS claim USING (shard_id)
    JOIN public.loader_streams AS stream USING (shard_id, gateway_id, boot_id)
    JOIN public.loader_unit_segments AS member USING (shard_id, ordinal)
    JOIN public.loader_units AS unit USING (shard_id, first_ordinal)
    JOIN public.loader_segment_trailers AS trailer ON trailer.segment_id = member.ordinal
    WHERE control.store_id = p_store AND control.restore_id IS NULL
        AND control.store_qualification IS NOT NULL AND control.recovery_qualification IS NOT NULL
        AND (shard.lease_epoch, shard.lease_holder) = (p_epoch, p_holder) AND shard.lease_until > clock_timestamp()
        AND claim.ordinal > p_after AND stream.loaded_through >= claim.segment_no
        AND (claim.flush_ns, claim.closed) = (member.flush_ns, member.closed)
        AND unit.target_incarnation IS NOT NULL AND unit.settled_at >= unit.first_finished_at
        AND unit.first_finished_at <= clock_timestamp() - interval '168 hours'
        AND unit.drop_counts->1 = '0'::jsonb
        AND NOT EXISTS (SELECT FROM public.loader_quarantine_receipts AS receipt WHERE receipt.ordinal = claim.ordinal)
        AND NOT EXISTS (SELECT FROM public.loader_slot_retirements AS admitted WHERE admitted.ordinal = claim.ordinal)
    ORDER BY claim.ordinal
    LIMIT greatest(0, least(coalesce(p_limit, 0), 256));
$$;

-- Discovery and GET are outside this transaction. Recheck ownership and
-- eligibility under both locks, then commit admission before sending a PUT.
CREATE FUNCTION public.loader_admit_retirement(p_store text, p_shard integer, p_epoch bigint,
    p_holder text, p_ordinal bigint, p_gateway text, p_boot text, p_segment bigint, p_first bigint,
    p_target text, p_digest text, p_write_id text, p_etag text, p_attempt text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
    PERFORM public.loader_retirement_require_durable();
    IF p_etag IS NULL OR p_etag COLLATE "C" !~ '^"[A-Za-z0-9._~-]+"$' THEN
        RAISE EXCEPTION 'retirement requires an exact object ETag' USING ERRCODE = '22023';
    END IF;
    PERFORM FROM public.loader_retirement_control FOR UPDATE;
    IF NOT FOUND THEN
        RETURN false;
    END IF;
    PERFORM FROM public.loader_shards WHERE shard_id = p_shard FOR UPDATE;
    INSERT INTO public.loader_slot_retirements
        (ordinal, attempt, store_id, target_incarnation, wire_sha256, write_id, etag)
    SELECT candidate.ordinal, p_attempt, p_store, p_target, p_digest, p_write_id, p_etag
    FROM public.loader_retirement_candidates(p_store, p_shard, p_epoch, p_holder, p_ordinal - 1, 1) AS candidate
    WHERE (candidate.ordinal, candidate.gateway_id, candidate.boot_id, candidate.segment_no,
        candidate.first_ordinal, candidate.target_incarnation, candidate.wire_sha256)
        = (p_ordinal, p_gateway, p_boot, p_segment, p_first, p_target, p_digest);
    RETURN FOUND;
END;
$$;

-- A successor may take the shard lease after admission. Only the capability
-- for this particular request can settle its acknowledged marker write.
CREATE FUNCTION public.loader_complete_retirement(p_ordinal bigint, p_attempt text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
    PERFORM public.loader_retirement_require_durable();
    PERFORM FROM public.loader_retirement_control FOR UPDATE;
    UPDATE public.loader_slot_retirements SET retired = true, terminal_evidence = 'conditional PUT acknowledged'
    WHERE (ordinal, attempt) = (p_ordinal, p_attempt) AND retired IS NULL;
    RETURN FOUND;
END;
$$;

-- Call with the first ordinal of the first unit to replay. The restore
-- operator waits for a committed 'ready' before resetting replay metadata.
CREATE FUNCTION public.loader_pause_retirement(p_restore text, p_replay_from bigint)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
    control public.loader_retirement_control;
BEGIN
    PERFORM public.loader_retirement_require_durable();
    IF p_restore IS NULL OR btrim(p_restore) = '' OR p_replay_from IS NULL OR p_replay_from < 1 THEN
        RAISE EXCEPTION 'restore requires an identity and replay cut' USING ERRCODE = '22023';
    END IF;
    SELECT * INTO STRICT control FROM public.loader_retirement_control FOR UPDATE;
    IF control.restore_id IS NOT NULL AND (control.restore_id, control.replay_from) <> (p_restore, p_replay_from) THEN
        RAISE EXCEPTION 'another restore already owns the pause' USING ERRCODE = '55000';
    END IF;
    UPDATE public.loader_retirement_control SET restore_id = p_restore, replay_from = p_replay_from;
    IF EXISTS (SELECT FROM public.loader_slot_retirements WHERE retired IS NULL) THEN
        RETURN 'pending';
    END IF;
    IF EXISTS (SELECT FROM public.loader_slot_retirements WHERE ordinal >= p_replay_from AND retired) THEN
        RETURN 'replay_payload_retired';
    END IF;
    RETURN 'ready';
END;
$$;

-- An unknown PUT may still be delivered. The restore operator must prove that
-- it drained and determine whether the payload was retired before clearing it.
CREATE FUNCTION public.loader_resolve_retirement(p_restore text, p_ordinal bigint, p_attempt text,
    p_retired boolean, p_evidence text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
    PERFORM public.loader_retirement_require_durable();
    IF p_restore IS NULL OR p_retired IS NULL OR coalesce(btrim(p_evidence), '') = '' THEN
        RAISE EXCEPTION 'retirement resolution requires drain and outcome evidence' USING ERRCODE = '22023';
    END IF;
    PERFORM FROM public.loader_retirement_control WHERE restore_id = p_restore FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'retirement resolution requires the matching durable pause' USING ERRCODE = '55000';
    END IF;
    UPDATE public.loader_slot_retirements SET retired = p_retired, terminal_evidence = p_evidence
    WHERE (ordinal, attempt) = (p_ordinal, p_attempt) AND retired IS NULL;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'retirement resolution requires the exact pending admission' USING ERRCODE = '55000';
    END IF;
END;
$$;

CREATE FUNCTION public.loader_resume_retirement(p_restore text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
    PERFORM public.loader_retirement_require_durable();
    PERFORM FROM public.loader_retirement_control WHERE restore_id = p_restore FOR UPDATE;
    IF NOT FOUND OR EXISTS (SELECT FROM public.loader_slot_retirements WHERE retired IS NULL) THEN
        RAISE EXCEPTION 'retirement resume requires the matching pause and drained requests' USING ERRCODE = '55000';
    END IF;
    UPDATE public.loader_retirement_control SET restore_id = NULL, replay_from = NULL;
END;
$$;

CREATE FUNCTION public.loader_record_quarantine(p_store text, p_shard integer, p_epoch bigint, p_holder text,
    p_ordinal bigint, p_gateway text, p_boot text, p_segment bigint, p_digest text, p_index integer,
    p_kind text, p_key text, p_body_sha text, p_evidence text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
    shard public.loader_shards;
BEGIN
    PERFORM public.loader_retirement_require_durable();
    PERFORM FROM public.loader_retirement_control FOR UPDATE;
    shard := public.loader_lock_lease(p_shard, p_epoch);
    IF shard.lease_holder IS DISTINCT FROM p_holder OR NOT EXISTS (
        SELECT FROM public.loader_segments AS claim
        LEFT JOIN public.loader_unit_segments AS member USING (ordinal)
        LEFT JOIN public.loader_units AS unit
            ON (unit.shard_id, unit.first_ordinal) = (member.shard_id, member.first_ordinal)
        WHERE (claim.shard_id, claim.ordinal, claim.gateway_id, claim.boot_id, claim.segment_no)
            = (p_shard, p_ordinal, p_gateway, p_boot, p_segment)
            AND (member.ordinal IS NULL OR (member.wire_sha256 = p_digest AND p_index < member.original_rows))
            AND (p_kind <> 'insert' OR unit.first_finished_at IS NULL)
    ) OR EXISTS (SELECT FROM public.loader_slot_retirements WHERE ordinal = p_ordinal) THEN
        RAISE EXCEPTION 'quarantine requires the exact available segment and lease' USING ERRCODE = '55000';
    END IF;
    INSERT INTO public.loader_quarantine_receipts (ordinal, record_index, store_id, wire_sha256, kind,
        object_key, body_sha256, evidence_ref)
    VALUES (p_ordinal, p_index, p_store, p_digest, p_kind, p_key, p_body_sha, p_evidence)
    ON CONFLICT DO NOTHING;
    IF FOUND THEN
        RETURN true;
    END IF;
    IF NOT EXISTS (
        SELECT FROM public.loader_quarantine_receipts
        WHERE (ordinal, record_index, store_id, wire_sha256, kind, object_key, body_sha256)
            = (p_ordinal, p_index, p_store, p_digest, p_kind, p_key, p_body_sha)
    ) THEN
        RAISE EXCEPTION 'quarantine receipt conflicts with existing evidence' USING ERRCODE = '55000';
    END IF;
    RETURN false;
END;
$$;

REVOKE ALL ON public.loader_retirement_control, public.loader_slot_retirements,
    public.loader_quarantine_receipts FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION
    public.loader_retirement_require_durable(),
    public.loader_retirement_candidates(text, integer, bigint, text, bigint, integer),
    public.loader_admit_retirement(text, integer, bigint, text, bigint, text, text, bigint, bigint,
        text, text, text, text, text),
    public.loader_complete_retirement(bigint, text),
    public.loader_pause_retirement(text, bigint),
    public.loader_resolve_retirement(text, bigint, text, boolean, text),
    public.loader_resume_retirement(text),
    public.loader_record_quarantine(text, integer, bigint, text, bigint, text, text, bigint, text, integer, text, text, text, text)
FROM PUBLIC;

DO $$
BEGIN
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'bind_loader') THEN
        GRANT EXECUTE ON FUNCTION
            public.loader_retirement_candidates(text, integer, bigint, text, bigint, integer),
            public.loader_admit_retirement(text, integer, bigint, text, bigint, text, text, bigint, bigint,
                text, text, text, text, text),
            public.loader_complete_retirement(bigint, text),
            public.loader_record_quarantine(text, integer, bigint, text, bigint, text, text, bigint, text, integer, text, text, text, text)
        TO bind_loader;
    END IF;
END;
$$;
