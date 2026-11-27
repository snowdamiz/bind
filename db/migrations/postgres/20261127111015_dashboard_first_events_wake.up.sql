CREATE INDEX loader_units_structured_settled_idx
    ON public.loader_units (shard_id, first_ordinal) INCLUDE (first_finished_at, settled_at, event_rows)
    WHERE snapshot_kind = 'registry' AND settled_at IS NOT NULL
        AND first_finished_at IS NOT NULL AND event_rows > 0;

-- A wake can overestimate the evidence in a mixed-project unit. Only
-- dashboard_admit_first_events may read the manifest and admit a run.
CREATE FUNCTION public.dashboard_first_events_wake(p_project bigint)
RETURNS TABLE (state text, wake_key text, run_id uuid)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
    journal record;
    cohort record;
    registry_version bigint;
BEGIN
    state := 'idle';
    IF p_project IS NULL OR p_project IS DISTINCT FROM public.event_visibility_project() THEN
        RETURN NEXT;
        RETURN;
    END IF;

    IF EXISTS (SELECT FROM public.dashboard_runs
        WHERE project_id = p_project AND trigger = 'first_structured_events') THEN
        state := 'complete';
        RETURN NEXT;
        RETURN;
    END IF;

    IF EXISTS (SELECT FROM public.dashboard_run_settings WHERE project_id = p_project AND autoplay = 'off') THEN
        RETURN NEXT;
        RETURN;
    END IF;
    SELECT * INTO journal FROM public.deletion_read_snapshot(p_project);
    IF NOT FOUND OR journal.decision <> 'exclude_records' OR jsonb_array_length(journal.rec_seqs) > 1024 THEN
        RETURN NEXT;
        RETURN;
    END IF;

    SELECT count(*) AS units,
        bit_xor(hash_record_extended(ROW(first_ordinal, first_finished_at, settled_at, event_rows), 0)) AS membership,
        sum(event_rows) AS max_project_events,
        count(*) FILTER (WHERE first_finished_at <= statement_timestamp() - interval '10 minutes') AS mature
    INTO cohort
    FROM (
        SELECT DISTINCT unit.first_ordinal, unit.first_finished_at, unit.settled_at, unit.event_rows
        FROM public.usage_ledger AS charge
        JOIN public.loader_unit_segments AS member ON member.ordinal = charge.segment_id
        JOIN public.loader_units AS unit USING (shard_id, first_ordinal)
        WHERE charge.project_id = p_project AND unit.snapshot_kind = 'registry'
            AND unit.settled_at IS NOT NULL AND unit.first_finished_at IS NOT NULL AND unit.event_rows > 0
    ) AS candidates;
    -- Unit rows and live parser rows can overcount the actual project signal.
    IF cohort.units = 0 OR (cohort.mature = 0 AND (cohort.max_project_events < 200 OR NOT EXISTS (
        SELECT FROM public.registry_live_versions WHERE project_id = p_project LIMIT 1 OFFSET 2
    ))) THEN
        RETURN NEXT;
        RETURN;
    END IF;

    SELECT snapshot_version INTO registry_version FROM public.registry_project_snapshots
    WHERE project_id = p_project ORDER BY snapshot_version DESC LIMIT 1;

    state := 'candidate';
    -- Reserve one deterministic run UUID for this producer and project.
    run_id := ('374ac520-9db0-4aa1-a22c-' || lpad(to_hex(p_project), 12, '0'))::uuid;
    -- A unit can cross the timer even when no rows change. Count every crossed
    -- deadline since the earliest eligible unit might follow a mixed or excluded one.
    wake_key := jsonb_build_array(cohort.units, cohort.membership, cohort.mature, registry_version, journal.epoch)::text;
    RETURN NEXT;
END;
$$;

REVOKE ALL ON FUNCTION public.dashboard_first_events_wake(bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.dashboard_first_events_wake(bigint) TO bind_worker;
