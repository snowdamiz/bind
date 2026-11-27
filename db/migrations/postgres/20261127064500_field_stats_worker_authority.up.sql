-- Match the journal writers' row lock before reading the scoped decision.
-- VOLATILE gives the snapshot query a fresh view after waiting for a writer
-- in a READ COMMITTED transaction. The row lock lasts through caller commit.
CREATE FUNCTION public.field_stats_lock_deletion_snapshot(p_project bigint)
RETURNS TABLE (epoch bigint, decision text, rec_seqs jsonb)
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    locked_epoch bigint;
BEGIN
    SELECT authority.epoch INTO locked_epoch
    FROM public.deletion_project_epochs AS authority
    WHERE authority.project_id = p_project
      AND authority.project_id = public.event_visibility_project()
      AND authority.org_id = nullif(current_setting('bind.org_id', true), '')::uuid
    FOR SHARE;
    IF FOUND THEN
        RETURN QUERY
        SELECT snapshot.epoch, snapshot.decision, snapshot.rec_seqs
        FROM public.deletion_read_snapshot(p_project) AS snapshot
        WHERE snapshot.epoch = locked_epoch;
    END IF;
END;
$$;

-- Check only the cached head before spending a ClickHouse scan. Publication
-- still checks the same authority after the aggregate comes back.
CREATE FUNCTION public.field_stats_refresh_status(
    p_project bigint, p_event text, p_cutoff_ns bigint, p_revision bigint, p_epoch bigint
) RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
AS $$
    SELECT CASE
        WHEN p_revision IS DISTINCT FROM public.field_stats_revision(p_project)
            OR head.cutoff_ns > p_cutoff_ns OR head.deletion_epoch > p_epoch THEN 'superseded'
        WHEN (head.cutoff_ns, head.source_revision, head.deletion_epoch) =
            (p_cutoff_ns, p_revision, p_epoch) THEN 'current'
        ELSE 'refresh'
    END
    FROM (VALUES (p_project, p_event)) AS target(project_id, event_type_id)
    LEFT JOIN public.field_stats_heads AS head USING (project_id, event_type_id)
    WHERE p_project = public.event_visibility_project()
$$;

REVOKE ALL ON FUNCTION public.field_stats_lock_deletion_snapshot(bigint),
    public.field_stats_refresh_status(bigint, text, bigint, bigint, bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.field_stats_lock_deletion_snapshot(bigint),
    public.field_stats_refresh_status(bigint, text, bigint, bigint, bigint) TO bind_worker;
