-- Lock order: qualified target (where applicable), shard, journal project rows
-- in project order, legacy state. The journal writer takes FOR UPDATE on the
-- same project row before appending and updating the legacy state.
LOCK TABLE public.deletion_project_epochs IN SHARE ROW EXCLUSIVE MODE;

CREATE FUNCTION public.loader_lock_deletion_project(p_project bigint) RETURNS boolean
LANGUAGE plpgsql SET search_path = pg_catalog
AS $$
DECLARE
    legacy_deleted boolean;
BEGIN
    PERFORM FROM public.deletion_project_epochs WHERE project_id = p_project FOR SHARE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'loader deletion authority is missing for project %', p_project USING ERRCODE = '55000';
    END IF;
    SELECT deleted INTO legacy_deleted FROM public.loader_raw_project_states
    WHERE project_id = p_project FOR SHARE;

    IF EXISTS (SELECT FROM public.deletion_requests WHERE project_id = p_project AND kind = 'project') THEN
        RETURN true;
    END IF;
    IF legacy_deleted IS DISTINCT FROM false OR EXISTS (
        SELECT FROM public.deletion_requests WHERE project_id = p_project AND kind IN ('actor', 'field')
    ) THEN
        RAISE EXCEPTION 'loader deletion decision is unresolved for project %', p_project USING ERRCODE = '55000';
    END IF;
    RETURN false;
END;
$$;

-- The mask contains only exclusions in the unit's original identity spans.
-- Project tombstones are true; exact exclusions are objects keyed by UInt64
-- decimal strings. The query-facing journal snapshot has a different budget.
CREATE FUNCTION public.loader_unit_deletion_mask(p_shard integer, p_first bigint) RETURNS jsonb
LANGUAGE plpgsql SET search_path = pg_catalog
AS $$
DECLARE
    project_policy jsonb;
    project bigint;
    exclusions jsonb := '{}';
    records jsonb;
BEGIN
    SELECT retention INTO STRICT project_policy FROM public.loader_units
    WHERE (shard_id, first_ordinal) = (p_shard, p_first);
    FOR project IN SELECT key::bigint FROM jsonb_object_keys(project_policy) AS keys(key) ORDER BY 1
    LOOP
        IF public.loader_lock_deletion_project(project) THEN
            exclusions := exclusions || jsonb_build_object(project::text, true);
        ELSE
            SELECT jsonb_object_agg(record.rec_seq::text, true) INTO records
            FROM public.loader_unit_segments AS member
            JOIN public.deletion_request_records AS record ON record.project_id = project
                AND record.rec_seq BETWEEN member.ordinal::numeric * 16777216
                    AND member.ordinal::numeric * 16777216 + member.original_rows - 1
            WHERE (member.shard_id, member.first_ordinal) = (p_shard, p_first);
            IF records IS NOT NULL THEN
                exclusions := exclusions || jsonb_build_object(project::text, records);
            END IF;
        END IF;
    END LOOP;
    RETURN exclusions;
END;
$$;

CREATE FUNCTION public.loader_lock_unit_deletion_mask(p_shard integer, p_epoch bigint, p_first bigint)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
BEGIN
    PERFORM public.loader_lock_unit(p_shard, p_epoch, p_first);
    RETURN public.loader_unit_deletion_mask(p_shard, p_first);
END;
$$;

CREATE FUNCTION public.loader_record_excluded(p_mask jsonb, p_project text, p_seq text) RETURNS boolean
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog
AS $$
    SELECT coalesce(p_mask->p_project = 'true'::jsonb OR (p_mask->p_project) ? p_seq, false)
$$;

CREATE FUNCTION public.loader_guard_prepared_deletions() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog
AS $$
DECLARE
    mask jsonb := public.loader_unit_deletion_mask(NEW.shard_id, NEW.first_ordinal);
BEGIN
    IF mask <> '{}' AND EXISTS (
        SELECT FROM public.loader_unit_parts AS part
        CROSS JOIN LATERAL ROWS FROM (jsonb_array_elements_text(part.rec_seqs),
            jsonb_array_elements(part.payloads)) AS member(seq, payload)
        WHERE (part.shard_id, part.first_ordinal) = (NEW.shard_id, NEW.first_ordinal)
            AND part.table_name = 'logs'
            AND public.loader_record_excluded(mask, member.payload->>1, member.seq)
    ) THEN
        RAISE EXCEPTION 'prepared manifest contains deleted records' USING ERRCODE = '55000';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER loader_guard_prepared_deletions
BEFORE UPDATE OF manifest_hash ON public.loader_units FOR EACH ROW
WHEN (OLD.manifest_hash IS NULL AND NEW.manifest_hash IS NOT NULL)
EXECUTE FUNCTION public.loader_guard_prepared_deletions();

-- This is the send-permit transition in loader_write_dispatch. Never edit a
-- reservation's membership, token or bytes. A revoked permit stays reserved
-- so the normal drain can record it as unsent and probe before a new repair.
CREATE FUNCTION public.loader_guard_dispatch_deletions() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog
AS $$
DECLARE
    mask jsonb := public.loader_unit_deletion_mask(NEW.shard_id, NEW.first_ordinal);
BEGIN
    IF mask <> '{}' AND EXISTS (
        SELECT FROM public.loader_unit_parts AS part
        CROSS JOIN LATERAL ROWS FROM (jsonb_array_elements_text(part.rec_seqs),
            jsonb_array_elements(part.payloads)) AS member(seq, payload)
        WHERE (part.shard_id, part.first_ordinal, part.chunk, part.table_name, part.partition_day)
            = (NEW.shard_id, NEW.first_ordinal, NEW.chunk, NEW.table_name, NEW.partition_day)
            AND NEW.missing ? member.seq
            AND public.loader_record_excluded(mask, member.payload->>1, member.seq)
    ) THEN
        RETURN NULL;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER loader_guard_dispatch_deletions
BEFORE UPDATE OF state ON public.loader_write_attempts FOR EACH ROW
WHEN (OLD.state = 'reserved' AND NEW.state = 'dispatched')
EXECUTE FUNCTION public.loader_guard_dispatch_deletions();

CREATE INDEX loader_write_attempts_unit_idx ON public.loader_write_attempts (shard_id, first_ordinal);

CREATE TABLE public.loader_deletion_followups (
    project_id bigint NOT NULL,
    request_id uuid NOT NULL,
    query_id uuid NOT NULL REFERENCES public.loader_write_attempts (query_id),
    rec_seqs jsonb NOT NULL CHECK (jsonb_typeof(rec_seqs) = 'array' AND jsonb_array_length(rec_seqs) > 0),
    PRIMARY KEY (project_id, request_id, query_id),
    FOREIGN KEY (project_id, request_id) REFERENCES public.deletion_requests (project_id, request_id)
);

CREATE FUNCTION public.loader_capture_deletion_followups(p_project bigint, p_request uuid, p_backfill boolean)
RETURNS void LANGUAGE sql SET search_path = pg_catalog
AS $$
    INSERT INTO public.loader_deletion_followups (project_id, request_id, query_id, rec_seqs)
    SELECT request.project_id, request.request_id, attempt.query_id, candidates.rec_seqs
    FROM public.deletion_requests AS request
    CROSS JOIN LATERAL (
        SELECT shard_id, first_ordinal FROM public.loader_units
        WHERE settled_at IS NULL AND retention ? request.project_id::text
        UNION ALL
        SELECT shard_id, first_ordinal FROM public.loader_units
        WHERE p_backfill AND settled_at >= request.requested_at AND retention ? request.project_id::text
    ) AS unit
    JOIN public.loader_write_attempts AS attempt USING (shard_id, first_ordinal)
    JOIN public.loader_unit_parts AS part USING (shard_id, first_ordinal, chunk, table_name, partition_day)
    CROSS JOIN LATERAL (
        SELECT jsonb_agg(member.seq ORDER BY member.seq::numeric) AS rec_seqs
        FROM ROWS FROM (jsonb_array_elements_text(part.rec_seqs),
            jsonb_array_elements(part.payloads)) AS member(seq, payload)
        WHERE (member.payload->>1)::bigint = request.project_id AND attempt.missing ? member.seq
            AND (request.kind <> 'record_ids' OR EXISTS (
                SELECT FROM public.deletion_request_records AS exact
                WHERE (exact.project_id, exact.request_id, exact.rec_seq)
                    = (request.project_id, request.request_id, member.seq::numeric)
            ))
    ) AS candidates
    WHERE (request.project_id, request.request_id) = (p_project, p_request)
        AND (attempt.state = 'dispatched' OR (attempt.state = 'terminal' AND attempt.evidence <> 'unsent'))
        AND candidates.rec_seqs IS NOT NULL
    ON CONFLICT DO NOTHING
$$;

CREATE FUNCTION public.loader_capture_deletion_epoch() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog
AS $$
BEGIN
    -- A transaction snapshot older than a committed send could miss its
    -- receipt even after winning the lock. The append must see that commit.
    IF current_setting('transaction_isolation') NOT IN ('read committed', 'read uncommitted') THEN
        RAISE EXCEPTION 'deletion append requires READ COMMITTED loader visibility' USING ERRCODE = '0A000';
    END IF;
    PERFORM public.loader_capture_deletion_followups(NEW.project_id, request_id, false)
    FROM public.deletion_requests WHERE (project_id, epoch) = (NEW.project_id, NEW.epoch);
    RETURN NULL;
END;
$$;

CREATE TRIGGER loader_capture_deletion_epoch
AFTER UPDATE OF epoch ON public.deletion_project_epochs FOR EACH ROW
WHEN (OLD.epoch IS DISTINCT FROM NEW.epoch)
EXECUTE FUNCTION public.loader_capture_deletion_epoch();

-- Include requests recorded before the new send fence was installed.
SELECT public.loader_capture_deletion_followups(project_id, request_id, true)
FROM public.deletion_requests;

CREATE VIEW public.loader_deletion_cleanup WITH (security_barrier = true) AS
SELECT followup.project_id, followup.request_id, followup.rec_seqs, attempt.query_id,
    attempt.incarnation, attempt.ingress_generation, attempt.shard_id, attempt.first_ordinal,
    attempt.chunk, attempt.table_name, attempt.partition_day, attempt.state, attempt.evidence,
    unit.settled_at, NOT EXISTS (
        SELECT FROM public.loader_write_attempts AS outstanding
        WHERE (outstanding.shard_id, outstanding.first_ordinal, outstanding.incarnation)
            = (attempt.shard_id, attempt.first_ordinal, attempt.incarnation)
            AND outstanding.state <> 'terminal'
    ) AS unit_writes_drained
FROM public.loader_deletion_followups AS followup
JOIN public.loader_write_attempts AS attempt USING (query_id)
JOIN public.loader_units AS unit USING (shard_id, first_ordinal)
JOIN public.deletion_project_epochs AS authority USING (project_id)
WHERE authority.project_id = nullif(current_setting('bind.project_id', true), '')::bigint
    AND authority.org_id = nullif(current_setting('bind.org_id', true), '')::uuid;

-- Finish uses authoritative exclusions even for a caller with older source
-- evidence. The first charge still validates against the frozen manifest.
ALTER FUNCTION public.loader_finish_unit(integer, bigint, bigint, text, jsonb)
    RENAME TO loader_finish_unit_before_deletions;
REVOKE EXECUTE ON FUNCTION public.loader_finish_unit_before_deletions(integer, bigint, bigint, text, jsonb)
    FROM bind_loader;

CREATE FUNCTION public.loader_finish_unit(p_shard integer, p_epoch bigint, p_first bigint,
    p_target text, p_segments jsonb) RETURNS TABLE(log_rows integer, event_rows integer)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    unit public.loader_units;
    mask jsonb;
BEGIN
    PERFORM public.loader_lock_lease(p_shard, p_epoch);
    SELECT * INTO STRICT unit FROM public.loader_units WHERE (shard_id, first_ordinal) = (p_shard, p_first);
    IF unit.settled_at IS NULL THEN
        mask := public.loader_unit_deletion_mask(p_shard, p_first);
        IF EXISTS (SELECT FROM public.loader_write_attempts
            WHERE (shard_id, first_ordinal) = (p_shard, p_first) AND state <> 'terminal') THEN
            RAISE EXCEPTION 'outstanding write prevents loader finish' USING ERRCODE = '55000';
        END IF;
        IF unit.first_finished_at IS NULL AND mask <> '{}' AND jsonb_typeof(p_segments) = 'object' THEN
            WITH excluded AS (
                SELECT div(member.seq::numeric, 16777216)::text AS segment,
                    mod(member.seq::numeric, 16777216)::integer + 1 AS position
                FROM public.loader_unit_parts AS part
                CROSS JOIN LATERAL ROWS FROM (jsonb_array_elements_text(part.rec_seqs),
                    jsonb_array_elements(part.payloads)) AS member(seq, payload)
                WHERE (part.shard_id, part.first_ordinal) = (p_shard, p_first) AND part.table_name = 'logs'
                    AND public.loader_record_excluded(mask, member.payload->>1, member.seq)
            ), evidence AS (
                SELECT segment, CASE WHEN jsonb_typeof(input->'records') = 'array' THEN jsonb_set(input, '{records}', (
                    SELECT coalesce(jsonb_agg(CASE WHEN excluded.position IS NOT NULL
                        AND jsonb_typeof(record->1) = 'boolean' AND record->2 IS NULL
                        THEN jsonb_set(record, '{1}', 'true') ELSE record END ORDER BY source.position), '[]')
                    FROM jsonb_array_elements(input->'records') WITH ORDINALITY AS source(record, position)
                    LEFT JOIN excluded ON excluded.segment = source_segment.segment
                        AND excluded.position = source.position
                )) ELSE input END AS input
                FROM jsonb_each(p_segments) AS source_segment(segment, input)
            )
            SELECT coalesce(jsonb_object_agg(segment, input), '{}') INTO p_segments FROM evidence;
        END IF;
    END IF;
    RETURN QUERY SELECT * FROM public.loader_finish_unit_before_deletions(p_shard, p_epoch, p_first, p_target, p_segments);
END;
$$;

-- The raw install sample also persists source content in PostgreSQL.
CREATE FUNCTION public.loader_guard_install_deletions() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
BEGIN
    IF public.loader_lock_deletion_project(NEW.project_id) OR EXISTS (
        SELECT FROM public.deletion_request_records AS exact
        WHERE exact.project_id = NEW.project_id AND exact.rec_seq = NEW.segment_id::numeric * 16777216 + NEW.record_index
    ) THEN
        RETURN NULL;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER loader_guard_install_deletions
BEFORE INSERT ON public.project_install_progress FOR EACH ROW
EXECUTE FUNCTION public.loader_guard_install_deletions();

ALTER FUNCTION public.loader_install_positions(integer, bigint) RENAME TO loader_install_positions_before_deletions;
REVOKE EXECUTE ON FUNCTION public.loader_install_positions_before_deletions(integer, bigint) FROM bind_loader;

CREATE FUNCTION public.loader_install_positions(p_shard integer, p_first bigint)
RETURNS TABLE(project_id bigint, segment_id bigint, record_index integer)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    candidate bigint;
    pending bigint[] := '{}';
    previous_project text := coalesce(current_setting('bind.project_id', true), '');
BEGIN
    FOR candidate IN
        SELECT DISTINCT ledger.project_id
        FROM public.loader_units AS unit
        JOIN public.loader_unit_segments AS segment USING (shard_id, first_ordinal)
        JOIN public.usage_ledger AS ledger ON ledger.segment_id = segment.ordinal
        JOIN public.loader_raw_project_states AS state ON state.project_id = ledger.project_id
        JOIN public.loader_raw_snapshots AS snapshot ON snapshot.version = unit.snapshot_version
        WHERE (unit.shard_id, unit.first_ordinal) = (p_shard, p_first)
            AND unit.settled_at IS NOT NULL AND unit.first_finished_at IS NOT NULL AND NOT state.deleted
            AND snapshot.projects->(ledger.project_id::text)->'registry_empty' = 'true'::jsonb
    LOOP
        PERFORM set_config('bind.project_id', candidate::text, true);
        IF NOT EXISTS (SELECT FROM public.project_install_progress AS progress WHERE progress.project_id = candidate) THEN
            pending := array_append(pending, candidate);
        END IF;
    END LOOP;
    PERFORM set_config('bind.project_id', previous_project, true);
    IF cardinality(pending) = 0 THEN
        RETURN;
    END IF;

    RETURN QUERY
        SELECT DISTINCT ON (ledger.project_id) ledger.project_id, ledger.segment_id,
            mod(position.seq::numeric, 16777216)::integer
        FROM public.loader_unit_parts AS part
        CROSS JOIN LATERAL ROWS FROM (jsonb_array_elements_text(part.rec_seqs),
            jsonb_array_elements(part.payloads)) AS position(seq, payload)
        JOIN public.usage_ledger AS ledger ON ledger.project_id = (position.payload->>1)::bigint
            AND ledger.segment_id = div(position.seq::numeric, 16777216)::bigint
        WHERE (part.shard_id, part.first_ordinal) = (p_shard, p_first) AND part.table_name = 'logs'
            AND ledger.project_id = ANY(pending)
            AND NOT EXISTS (SELECT FROM public.deletion_request_records AS exact
                WHERE (exact.project_id, exact.rec_seq) = (ledger.project_id, position.seq::numeric))
        ORDER BY ledger.project_id, position.seq::numeric;
END;
$$;

-- The original raw sample helper locks legacy state. Take the journal lock
-- first even when called outside the loader's finish transaction.
ALTER FUNCTION public.loader_observe_raw_install_record(bigint, bigint, integer, bigint, text, text, text, smallint, text)
    RENAME TO loader_observe_raw_install_record_before_deletions;
REVOKE EXECUTE ON FUNCTION public.loader_observe_raw_install_record_before_deletions(
    bigint, bigint, integer, bigint, text, text, text, smallint, text) FROM bind_loader;

CREATE FUNCTION public.loader_observe_raw_install_record(p_project bigint, p_segment bigint, p_index integer,
    p_observed_ns bigint, p_service text, p_env text, p_release text, p_severity smallint, p_body text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
BEGIN
    IF public.loader_lock_deletion_project(p_project) THEN
        RETURN false;
    END IF;
    RETURN public.loader_observe_raw_install_record_before_deletions(
        p_project, p_segment, p_index, p_observed_ns, p_service, p_env, p_release, p_severity, p_body);
END;
$$;

REVOKE ALL ON public.loader_deletion_followups, public.loader_deletion_cleanup FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.loader_lock_deletion_project(bigint),
    public.loader_unit_deletion_mask(integer, bigint), public.loader_lock_unit_deletion_mask(integer, bigint, bigint),
    public.loader_record_excluded(jsonb, text, text), public.loader_guard_prepared_deletions(),
    public.loader_guard_dispatch_deletions(), public.loader_capture_deletion_followups(bigint, uuid, boolean),
    public.loader_capture_deletion_epoch(), public.loader_guard_install_deletions(),
    public.loader_install_positions(integer, bigint),
    public.loader_observe_raw_install_record(bigint, bigint, integer, bigint, text, text, text, smallint, text),
    public.loader_finish_unit(integer, bigint, bigint, text, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.loader_lock_unit_deletion_mask(integer, bigint, bigint)
    TO bind_loader, bind_load_dispatcher;
GRANT EXECUTE ON FUNCTION public.loader_finish_unit(integer, bigint, bigint, text, jsonb) TO bind_loader;
GRANT EXECUTE ON FUNCTION public.loader_install_positions(integer, bigint) TO bind_loader;
GRANT EXECUTE ON FUNCTION public.loader_observe_raw_install_record(
    bigint, bigint, integer, bigint, text, text, text, smallint, text) TO bind_loader;
GRANT SELECT ON public.loader_deletion_cleanup TO bind_worker;
