CREATE FUNCTION public.dashboard_prepare_suggestion_acceptance(
    p_project bigint, p_user uuid, p_suggestion uuid, p_expected bigint
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
    journal record;
    offer record;
    live_head bigint;
    live_snapshot jsonb;
BEGIN
    IF NOT public.dashboard_run_lock_project(p_project) OR NOT public.dashboard_user_can_edit(p_project, p_user) THEN
        RETURN '{"status":"not_found"}';
    END IF;
    SELECT * INTO journal FROM public.field_stats_lock_deletion_snapshot(p_project);
    IF NOT FOUND OR journal.decision <> 'exclude_records' THEN
        RETURN '{"status":"not_found"}';
    END IF;
    SELECT stored.status, stored.decided_by, stored.accepted_revision, stored.expires_at, stored.patch,
           run.id AS run_id, coalesce((run.stages -> 8 ->> 'revision')::bigint, run.base_revision) AS expected_head
    INTO offer
    FROM public.dashboard_suggestions AS stored
    JOIN public.dashboard_runs AS run ON (run.project_id, run.id) = (stored.project_id, stored.run_id)
    WHERE (stored.project_id, stored.id) = (p_project, p_suggestion)
      AND run.status = 'finished' AND run.deletion_epoch = journal.epoch;
    IF NOT FOUND THEN
        RETURN '{"status":"not_found"}';
    END IF;
    IF offer.status = 'accepted' AND offer.decided_by = p_user THEN
        RETURN jsonb_build_object('status', 'accepted', 'revision', offer.accepted_revision::text);
    END IF;
    IF offer.status <> 'open' OR offer.expires_at <= clock_timestamp() THEN
        RETURN '{"status":"not_open"}';
    END IF;
    SELECT dashboard.head_revision, revision.snapshot INTO live_head, live_snapshot
        FROM public.dashboards AS dashboard
        LEFT JOIN public.dashboard_revisions AS revision
          ON (revision.project_id, revision.revision) = (dashboard.project_id, dashboard.head_revision)
        WHERE dashboard.project_id = p_project;
    IF p_expected IS DISTINCT FROM offer.expected_head OR live_head IS DISTINCT FROM offer.expected_head THEN
        RETURN '{"status":"stale_revision"}';
    END IF;
    RETURN jsonb_build_object('status', 'ready', 'run', offer.run_id, 'patch', offer.patch,
        'snapshot', coalesce(live_snapshot, '{"spec_version":1,"pages":[],"items":[]}'::jsonb));
END;
$$;

REVOKE ALL ON FUNCTION public.dashboard_prepare_suggestion_acceptance(bigint, uuid, uuid, bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.dashboard_prepare_suggestion_acceptance(bigint, uuid, uuid, bigint) TO bind_api;

CREATE FUNCTION public.dashboard_capture_accepted_suggestion() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
    prior_snapshot jsonb;
    current_snapshot jsonb;
    current_changes jsonb;
    applied jsonb;
    bindings jsonb;
BEGIN
    IF NEW.patch -> 'version' IS DISTINCT FROM '1'::jsonb THEN
        RETURN NULL;
    END IF;
    SELECT previous.snapshot, published.snapshot, entry.changes
    INTO STRICT prior_snapshot, current_snapshot, current_changes
    FROM public.dashboard_changelog AS entry
    JOIN public.dashboard_revisions AS published USING (project_id, revision)
    LEFT JOIN public.dashboard_revisions AS previous
      ON (previous.project_id, previous.revision) = (entry.project_id, entry.base_revision)
    WHERE (entry.project_id, entry.revision) = (NEW.project_id, NEW.accepted_revision)
      AND entry.actor_kind = 'user' AND entry.actor_id = NEW.decided_by::text AND entry.trigger = 'suggestion_accepted';
    IF current_changes IS DISTINCT FROM (NEW.patch -> 'ops') THEN
        RAISE EXCEPTION 'accepted dashboard changes differ from the stored offer' USING ERRCODE = '22023';
    END IF;

    WITH old_nodes AS MATERIALIZED (SELECT * FROM public.dashboard_suppression_nodes(prior_snapshot)),
         new_nodes AS MATERIALIZED (SELECT * FROM public.dashboard_suppression_nodes(current_snapshot)),
         operations AS (SELECT * FROM jsonb_array_elements(current_changes) WITH ORDINALITY AS op(change, ordinal)),
         candidates AS (
             SELECT DISTINCT ON (after_node.id) after_node.id, after_node.spec,
                 jsonb_build_object('op', CASE WHEN before_node.spec IS NULL THEN 'add_item' ELSE 'replace_item' END,
                     'item', after_node.id, 'candidate_key', change ->> 'candidate_key',
                     'archetype', change ->> 'archetype') AS metadata
             FROM operations
             JOIN new_nodes AS after_node ON after_node.kind = 'item' AND after_node.id = change ->> 'item'
             LEFT JOIN old_nodes AS before_node ON (before_node.kind, before_node.id) = (after_node.kind, after_node.id)
             WHERE change ->> 'op' IN ('add_item', 'replace_item')
               AND change ->> 'candidate_key' COLLATE "C" ~ '^[0-9a-f]{64}$'
               AND change ->> 'archetype' COLLATE "C" ~ '^[a-z][a-z0-9_]{0,63}$'
               AND (before_node.spec IS NULL OR before_node.spec -> 'query' IS DISTINCT FROM after_node.spec -> 'query')
             ORDER BY after_node.id, ordinal DESC
         ), renames AS (
             SELECT DISTINCT after_node.kind, after_node.id, jsonb_build_object('op', 'rename',
                 'target_kind', after_node.kind, 'target_id', after_node.id, 'title', after_node.spec ->> 'title') AS metadata
             FROM operations
             JOIN new_nodes AS after_node ON after_node.id = coalesce(change ->> 'item', change ->> 'section', change ->> 'page')
             JOIN old_nodes AS before_node ON (before_node.kind, before_node.id) = (after_node.kind, after_node.id)
             WHERE before_node.spec -> 'title' IS DISTINCT FROM after_node.spec -> 'title'
               AND change ->> 'rename_to' = after_node.spec ->> 'title'
         )
    SELECT
        (SELECT coalesce(jsonb_agg(change ORDER BY kind, id), '[]') FROM (
            SELECT 'candidate' AS kind, id, metadata AS change FROM candidates
            UNION ALL SELECT 'rename', id, metadata FROM renames
        ) AS effects),
        (SELECT coalesce(jsonb_object_agg(id, metadata - ARRAY['op', 'item']), '{}')
            FROM candidates WHERE spec #>> '{ownership,origin}' = 'agent')
    INTO applied, bindings;

    IF applied <> '[]' THEN
        INSERT INTO public.dashboard_revision_suppression_metadata AS existing(project_id, revision, bindings, applied)
        VALUES (NEW.project_id, NEW.accepted_revision, bindings, applied)
        ON CONFLICT (project_id, revision) DO UPDATE
            SET bindings = existing.bindings || EXCLUDED.bindings, applied = EXCLUDED.applied;
    END IF;
    RETURN NULL;
END;
$$;

CREATE TRIGGER dashboard_capture_accepted_suggestion AFTER UPDATE OF status ON public.dashboard_suggestions
    FOR EACH ROW WHEN (OLD.status <> 'accepted' AND NEW.status = 'accepted')
    EXECUTE FUNCTION public.dashboard_capture_accepted_suggestion();
REVOKE ALL ON FUNCTION public.dashboard_capture_accepted_suggestion() FROM PUBLIC;
