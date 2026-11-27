CREATE FUNCTION public.dashboard_admit_first_events(p_project bigint, p_id uuid)
RETURNS TABLE (status text, first_event_ns bigint, published_event_types bigint, total_events bigint)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    journal record;
    prior public.dashboard_runs%ROWTYPE;
    signal jsonb;
BEGIN
    IF NOT public.dashboard_run_lock_project(p_project) THEN
        status := 'scope_denied';
        RETURN NEXT;
        RETURN;
    END IF;
    IF p_id IS NULL OR p_id = '00000000-0000-0000-0000-000000000000'::uuid THEN
        status := 'invalid_signal';
        RETURN NEXT;
        RETURN;
    END IF;

    -- Use the same lock order as dashboard_run_admit and hold the journal
    -- through the manifest read and admission.
    SELECT * INTO journal FROM public.field_stats_lock_deletion_snapshot(p_project);
    IF NOT FOUND OR journal.decision <> 'exclude_records' OR jsonb_array_length(journal.rec_seqs) > 1024 THEN
        status := 'deletion_changed';
        RETURN NEXT;
        RETURN;
    END IF;

    SELECT * INTO prior FROM public.dashboard_runs WHERE (project_id, id) = (p_project, p_id);
    IF FOUND THEN
        IF prior.trigger <> 'first_structured_events' THEN
            status := 'request_conflict';
        ELSIF prior.deletion_epoch <> journal.epoch THEN
            status := 'deletion_changed';
        ELSE
            status := 'replay';
            signal := prior.signal;
        END IF;
    ELSIF EXISTS (
        SELECT FROM public.dashboard_runs WHERE project_id = p_project AND trigger = 'first_structured_events'
    ) THEN
        status := 'already_triggered';
    ELSE
        -- The ledger identifies charged segments in the project. The event
        -- parts supply individual record identities and their project.
        WITH charged_units AS (
            SELECT DISTINCT member.shard_id, member.first_ordinal
            FROM public.usage_ledger AS charge
            JOIN public.loader_unit_segments AS member ON member.ordinal = charge.segment_id
            WHERE charge.project_id = p_project
        ), eligible AS (
            SELECT unit.first_finished_at
            FROM charged_units JOIN public.loader_units AS unit USING (shard_id, first_ordinal)
            CROSS JOIN LATERAL (
                SELECT 1
                FROM public.loader_unit_parts AS part
                CROSS JOIN LATERAL ROWS FROM (
                    jsonb_array_elements_text(part.rec_seqs), jsonb_array_elements(part.payloads)
                ) AS member(seq, payload)
                JOIN public.usage_ledger AS charge ON charge.project_id = p_project
                    AND charge.segment_id = div(member.seq::numeric, 16777216)::bigint
                WHERE (part.shard_id, part.first_ordinal, part.table_name) =
                      (unit.shard_id, unit.first_ordinal, 'events')
                  AND (member.payload->>1)::bigint = p_project
                  AND NOT (journal.rec_seqs ? member.seq)
                LIMIT 200
            ) AS event_row
            WHERE unit.snapshot_kind = 'registry' AND unit.settled_at IS NOT NULL
              AND unit.first_finished_at IS NOT NULL AND unit.event_rows > 0
            ORDER BY unit.first_finished_at, unit.shard_id, unit.first_ordinal
            LIMIT 200
        ), events AS (
            SELECT (extract(epoch FROM min(first_finished_at)) * 1000000000)::bigint AS first_ns,
                   count(*) AS event_count
            FROM eligible
        )
        SELECT events.first_ns, published.type_count, events.event_count
        INTO first_event_ns, published_event_types, total_events
        FROM events
        CROSS JOIN LATERAL (
            SELECT count(*) AS type_count
            FROM (
                SELECT DISTINCT spec.event_type_id
                FROM public.registry_live_versions AS live
                JOIN public.registry_parser_specs AS spec
                  ON (spec.project_id, spec.template_id, spec.version) =
                     (live.project_id, live.template_id, live.parser_version)
                WHERE events.event_count > 0 AND live.project_id = p_project
                  AND spec.spec->>'status' IN ('active', 'provisional')
                LIMIT 3
            ) AS event_types
        ) AS published;

        IF total_events = 0 THEN
            status := 'not_due';
        ELSE
            signal := jsonb_build_object('first_event_ns', first_event_ns,
                'published_event_types', published_event_types, 'total_events', total_events);
            status := public.dashboard_run_admit(p_project, p_id, 'first_structured_events', NULL, signal);
        END IF;
    END IF;

    IF status = 'replay' THEN
        first_event_ns := (signal->>'first_event_ns')::bigint;
        published_event_types := (signal->>'published_event_types')::bigint;
        total_events := (signal->>'total_events')::bigint;
    ELSIF status <> 'admitted' THEN
        first_event_ns := NULL;
        published_event_types := NULL;
        total_events := NULL;
    END IF;
    RETURN NEXT;
END;
$$;

REVOKE ALL ON FUNCTION public.dashboard_admit_first_events(bigint, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.dashboard_admit_first_events(bigint, uuid) TO bind_worker;
