CREATE FUNCTION public.read_chat_schema_stats(
    p_project bigint, p_thread uuid, p_epoch bigint, p_cutoff_ns bigint,
    p_event text DEFAULT NULL, p_fields text[] DEFAULT NULL
) RETURNS TABLE (event_type_id text, event_count bigint, null_rates jsonb)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
AS $$
    WITH authority AS MATERIALIZED (
        SELECT project.id, public.field_stats_revision(project.id) AS revision
        FROM public.projects AS project
        JOIN public.memberships AS member ON member.org_id = project.org_id
            AND member.user_id = nullif(current_setting('bind.user_id', true), '')::uuid
        JOIN public.chat_threads AS thread ON (thread.project_id, thread.user_id, thread.id)
            = (project.id, member.user_id, p_thread)
        CROSS JOIN LATERAL public.deletion_read_snapshot(project.id) AS journal
        WHERE project.id = p_project
          AND (project.access = 'org' OR member.role IN ('owner', 'admin'))
          AND journal.epoch = p_epoch AND journal.decision = 'exclude_records'
          AND jsonb_array_length(journal.rec_seqs) <= 1024
    )
    SELECT head.event_type_id, head.event_count,
        CASE WHEN p_event IS NOT NULL AND cardinality(p_fields) <= 40 THEN (
            SELECT jsonb_object_agg(stats.field_id, round(stats.null_rate, 6))
            FROM public.field_stats AS stats
            JOIN public.registry_fields AS field ON (field.project_id, field.event_type_id, field.id)
                = (stats.project_id, stats.event_type_id, stats.field_id) AND field.retired_at IS NULL
            WHERE (stats.project_id, stats.event_type_id) = (head.project_id, head.event_type_id)
              AND stats.field_id = ANY(p_fields)
        ) END
    FROM authority
    JOIN public.field_stats_heads AS head ON head.project_id = authority.id
        AND head.source_revision = authority.revision AND head.deletion_epoch = p_epoch
    JOIN public.registry_event_types AS event ON (event.project_id, event.id) = (head.project_id, head.event_type_id)
    WHERE head.cutoff_ns <= p_cutoff_ns AND (p_event IS NULL OR head.event_type_id = p_event)
$$;

REVOKE ALL ON FUNCTION public.read_chat_schema_stats(bigint, uuid, bigint, bigint, text, text[]) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.read_chat_schema_stats(bigint, uuid, bigint, bigint, text, text[]) TO bind_api;
