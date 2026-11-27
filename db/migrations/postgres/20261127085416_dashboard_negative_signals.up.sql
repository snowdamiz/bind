CREATE TABLE public.dashboard_revision_suppression_metadata (
    project_id bigint NOT NULL,
    revision bigint NOT NULL,
    bindings jsonb NOT NULL,
    applied jsonb NOT NULL DEFAULT '[]',
    PRIMARY KEY (project_id, revision),
    FOREIGN KEY (project_id, revision) REFERENCES public.dashboard_changelog ON DELETE CASCADE
);

CREATE TABLE public.dashboard_archetype_suppressions (
    project_id bigint NOT NULL REFERENCES public.projects ON DELETE CASCADE,
    archetype text NOT NULL,
    last_deleted_at timestamptz NOT NULL,
    expires_at timestamptz,
    PRIMARY KEY (project_id, archetype)
);

CREATE TABLE public.dashboard_rename_suppressions (
    project_id bigint NOT NULL REFERENCES public.projects ON DELETE CASCADE,
    target_id text COLLATE "C" NOT NULL,
    title text COLLATE "C" NOT NULL,
    PRIMARY KEY (project_id, target_id, title)
);

ALTER TABLE public.dashboard_revision_suppression_metadata ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.dashboard_revision_suppression_metadata FORCE ROW LEVEL SECURITY;
CREATE POLICY dashboard_revision_suppression_metadata_scope ON public.dashboard_revision_suppression_metadata
    USING (project_id = (SELECT public.event_visibility_project()));
ALTER TABLE public.dashboard_archetype_suppressions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.dashboard_archetype_suppressions FORCE ROW LEVEL SECURITY;
CREATE POLICY dashboard_archetype_suppressions_scope ON public.dashboard_archetype_suppressions
    USING (project_id = (SELECT public.event_visibility_project()));
ALTER TABLE public.dashboard_rename_suppressions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.dashboard_rename_suppressions FORCE ROW LEVEL SECURITY;
CREATE POLICY dashboard_rename_suppressions_scope ON public.dashboard_rename_suppressions
    USING (project_id = (SELECT public.event_visibility_project()));
REVOKE ALL ON public.dashboard_revision_suppression_metadata, public.dashboard_archetype_suppressions,
    public.dashboard_rename_suppressions FROM PUBLIC, bind_api, bind_worker;

CREATE FUNCTION public.dashboard_suppression_nodes(p_snapshot jsonb)
RETURNS TABLE(kind text, id text, spec jsonb)
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog AS $$
    SELECT 'item', item ->> 'id', item FROM jsonb_array_elements(p_snapshot -> 'items') AS entry(item)
    UNION ALL
    SELECT 'page', page ->> 'id', page FROM jsonb_array_elements(p_snapshot -> 'pages') AS entry(page)
    UNION ALL
    SELECT 'section', section ->> 'id', section FROM jsonb_array_elements(p_snapshot -> 'pages') AS entry(page)
    CROSS JOIN LATERAL jsonb_array_elements(CASE WHEN jsonb_typeof(page -> 'sections') = 'array'
        THEN page -> 'sections' ELSE '[]'::jsonb END) AS child(section)
$$;

-- Copy the prior revision's trusted bindings only across continuous agent item IDs.
-- Manual save computes its retire_item changelog on the server under the head CAS.
CREATE FUNCTION public.dashboard_capture_manual_deletions() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
    prior jsonb;
    published jsonb;
    carried jsonb;
    removed jsonb;
BEGIN
    IF NEW.base_revision IS NULL OR NEW.project_id IS DISTINCT FROM public.event_visibility_project() THEN
        RETURN NULL;
    END IF;
    SELECT bindings INTO prior FROM public.dashboard_revision_suppression_metadata
        WHERE (project_id, revision) = (NEW.project_id, NEW.base_revision);
    IF prior IS NULL OR prior = '{}' THEN
        RETURN NULL;
    END IF;
    SELECT snapshot INTO STRICT published FROM public.dashboard_revisions
        WHERE (project_id, revision) = (NEW.project_id, NEW.revision);

    SELECT jsonb_object_agg(id, binding) INTO carried
    FROM jsonb_each(prior) AS bound(id, binding)
    WHERE published -> 'items' @> jsonb_build_array(jsonb_build_object(
        'id', id, 'ownership', jsonb_build_object('origin', 'agent')));
    IF carried IS NOT NULL THEN
        INSERT INTO public.dashboard_revision_suppression_metadata(project_id, revision, bindings)
        VALUES (NEW.project_id, NEW.revision, carried);
    END IF;

    IF NEW.actor_kind <> 'user' OR NEW.trigger <> 'manual_edit'
        OR NEW.actor_id IS DISTINCT FROM nullif(current_setting('bind.user_id', true), '') THEN
        RETURN NULL;
    END IF;
    SELECT jsonb_agg(binding) INTO removed
    FROM jsonb_each(prior) AS bound(id, binding)
    WHERE NEW.changes @> jsonb_build_array(jsonb_build_object('op', 'retire_item', 'item', id))
      AND NOT (published -> 'items' @> jsonb_build_array(jsonb_build_object('id', id)));
    IF removed IS NULL THEN
        RETURN NULL;
    END IF;

    INSERT INTO public.dashboard_suppressions AS suppression(project_id, candidate_key, expires_at)
    SELECT DISTINCT NEW.project_id, binding ->> 'candidate_key', 'infinity'::timestamptz
    FROM jsonb_array_elements(removed) AS entry(binding)
    ORDER BY 2
    ON CONFLICT (project_id, candidate_key) DO UPDATE SET expires_at = EXCLUDED.expires_at
        WHERE suppression.expires_at < EXCLUDED.expires_at;

    INSERT INTO public.dashboard_archetype_suppressions AS suppression(project_id, archetype, last_deleted_at, expires_at)
    SELECT NEW.project_id, binding ->> 'archetype', NEW.created_at,
        CASE WHEN count(*) >= 2 THEN NEW.created_at + interval '2160 hours' END
    FROM jsonb_array_elements(removed) AS entry(binding)
    GROUP BY binding ->> 'archetype'
    ON CONFLICT (project_id, archetype) DO UPDATE SET
        expires_at = greatest(suppression.expires_at, EXCLUDED.expires_at,
            CASE WHEN suppression.last_deleted_at > EXCLUDED.last_deleted_at - interval '2160 hours'
                THEN EXCLUDED.last_deleted_at + interval '2160 hours' END),
        last_deleted_at = greatest(suppression.last_deleted_at, EXCLUDED.last_deleted_at);
    RETURN NULL;
END;
$$;

CREATE TRIGGER dashboard_capture_manual_deletions AFTER INSERT ON public.dashboard_changelog
    FOR EACH ROW EXECUTE FUNCTION public.dashboard_capture_manual_deletions();

-- The worker calls this at the revision CAS in its fenced publication transaction.
-- Only resolved final changes from the assembled snapshot belong in p_applied.
CREATE FUNCTION public.dashboard_publish_agent_revision(
    p_project bigint, p_expected bigint, p_run uuid, p_lease uuid,
    p_snapshot jsonb, p_summary text, p_changes jsonb, p_suggested integer, p_applied jsonb
) RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
    run_trigger text;
    published bigint;
    previous jsonb;
    change jsonb;
    operation text;
    target_kind text;
    target_id text;
    before_spec jsonb;
    after_spec jsonb;
    bindings jsonb := '{}';
    renames text[] := '{}';
BEGIN
    IF public.dashboard_run_step(p_project, p_run, 'publication', p_lease, NULL, NULL, NULL)
        ->> 'status' IS DISTINCT FROM 'apply' THEN
        RAISE EXCEPTION 'dashboard agent publication is not authorized' USING ERRCODE = '55000';
    END IF;
    IF jsonb_typeof(p_applied) IS DISTINCT FROM 'array' OR octet_length(p_applied::text) > 65536 THEN
        RAISE EXCEPTION 'invalid dashboard applied metadata' USING ERRCODE = '22023';
    END IF;
    IF jsonb_array_length(p_applied) > 256 THEN
        RAISE EXCEPTION 'too many dashboard applied changes' USING ERRCODE = '22023';
    END IF;
    SELECT trigger INTO STRICT run_trigger FROM public.dashboard_runs WHERE (project_id, id) = (p_project, p_run);
    SELECT snapshot INTO previous FROM public.dashboard_revisions WHERE (project_id, revision) = (p_project, p_expected);

    published := public.dashboard_publish_revision(p_project, p_expected, p_snapshot, 'agent',
        'run_' || p_run::text, run_trigger, p_summary, p_changes, p_suggested);
    FOR change IN SELECT value FROM jsonb_array_elements(p_applied) LOOP
        operation := change ->> 'op';
        IF operation IN ('add_item', 'replace_item') THEN
            target_kind := 'item';
            target_id := change ->> 'item';
        ELSIF operation = 'rename' THEN
            target_kind := change ->> 'target_kind';
            target_id := change ->> 'target_id';
        ELSE
            RAISE EXCEPTION 'unknown dashboard applied change' USING ERRCODE = '22023';
        END IF;
        IF NOT coalesce(target_id COLLATE "C" ~ CASE target_kind
            WHEN 'item' THEN '^itm_[0-9A-Za-z]{4,64}$'
            WHEN 'page' THEN '^pg_[0-9A-Za-z]{4,64}$'
            WHEN 'section' THEN '^sec_[0-9A-Za-z_]{1,64}$'
        END, false) THEN
            RAISE EXCEPTION 'invalid dashboard applied target' USING ERRCODE = '22023';
        END IF;
        SELECT spec INTO before_spec FROM public.dashboard_suppression_nodes(previous)
            WHERE (kind, id) = (target_kind, target_id);
        SELECT spec INTO after_spec FROM public.dashboard_suppression_nodes(p_snapshot)
            WHERE (kind, id) = (target_kind, target_id);
        IF operation = 'rename' THEN
            IF change - ARRAY['op', 'target_kind', 'target_id', 'title'] <> '{}'
                OR jsonb_typeof(change -> 'title') IS DISTINCT FROM 'string'
                OR char_length(change ->> 'title') NOT BETWEEN 1 AND 160
                OR before_spec -> 'title' IS NULL
                OR before_spec -> 'title' IS NOT DISTINCT FROM after_spec -> 'title'
                OR after_spec -> 'title' IS DISTINCT FROM change -> 'title'
                OR target_id = ANY(renames) THEN
                RAISE EXCEPTION 'dashboard rename metadata does not match the published revision' USING ERRCODE = '22023';
            END IF;
            renames := array_append(renames, target_id);
        ELSE
            IF change - ARRAY['op', 'item', 'candidate_key', 'archetype'] <> '{}'
                OR jsonb_typeof(change -> 'candidate_key') IS DISTINCT FROM 'string'
                OR NOT coalesce(change ->> 'candidate_key' COLLATE "C" ~ '^[0-9a-f]{64}$', false)
                OR NOT coalesce(change ->> 'archetype' COLLATE "C" ~ '^[a-z][a-z0-9_]{0,63}$', false)
                OR after_spec #>> '{ownership,origin}' IS DISTINCT FROM 'agent'
                OR after_spec #> '{provenance,archetype}' IS DISTINCT FROM change -> 'archetype'
                OR bindings ? target_id
                OR (operation = 'add_item' AND before_spec IS NOT NULL)
                OR (operation = 'replace_item' AND (before_spec IS NULL
                    OR before_spec -> 'query' IS NOT DISTINCT FROM after_spec -> 'query')) THEN
                RAISE EXCEPTION 'dashboard candidate metadata does not match the published revision' USING ERRCODE = '22023';
            END IF;
            bindings := bindings || jsonb_build_object(target_id, change - ARRAY['op', 'item']);
        END IF;
    END LOOP;

    IF p_applied <> '[]' THEN
        INSERT INTO public.dashboard_revision_suppression_metadata AS metadata(project_id, revision, bindings, applied)
        VALUES (p_project, published, bindings, p_applied)
        ON CONFLICT (project_id, revision) DO UPDATE
            SET bindings = metadata.bindings || EXCLUDED.bindings, applied = EXCLUDED.applied;
    END IF;
    RETURN published;
END;
$$;

CREATE FUNCTION public.dashboard_capture_reverted_changes(p_project bigint, p_target bigint, p_revert bigint)
RETURNS void LANGUAGE plpgsql SET search_path = pg_catalog AS $$
DECLARE
    applied jsonb;
    restored jsonb;
BEGIN
    SELECT metadata.applied INTO applied FROM public.dashboard_revision_suppression_metadata AS metadata
        WHERE (project_id, revision) = (p_project, p_target);
    INSERT INTO public.dashboard_suppressions AS suppression(project_id, candidate_key, expires_at)
    SELECT DISTINCT p_project, change ->> 'candidate_key', 'infinity'::timestamptz
    FROM jsonb_array_elements(applied) AS entry(change)
    WHERE change ->> 'op' IN ('add_item', 'replace_item')
    ORDER BY 2
    ON CONFLICT (project_id, candidate_key) DO UPDATE SET expires_at = EXCLUDED.expires_at
        WHERE suppression.expires_at < EXCLUDED.expires_at;

    INSERT INTO public.dashboard_rename_suppressions(project_id, target_id, title)
    SELECT p_project, change ->> 'target_id', change ->> 'title'
    FROM jsonb_array_elements(applied) AS entry(change)
    WHERE change ->> 'op' = 'rename'
    ON CONFLICT DO NOTHING;

    -- A revert can restore an earlier candidate or remove the binding from an undone repair.
    SELECT jsonb_object_agg(restored_item ->> 'id', coalesce(earlier.bindings -> (restored_item ->> 'id'), 'null'))
        INTO restored
    FROM public.dashboard_revisions AS before_revision
    JOIN public.dashboard_revisions AS current_revision ON (current_revision.project_id, current_revision.revision)
        = (p_project, p_revert)
    LEFT JOIN public.dashboard_revision_suppression_metadata AS earlier
        ON (earlier.project_id, earlier.revision) = (before_revision.project_id, before_revision.revision)
    LEFT JOIN public.dashboard_revision_suppression_metadata AS target
        ON (target.project_id, target.revision) = (p_project, p_target)
    CROSS JOIN LATERAL jsonb_array_elements(current_revision.snapshot -> 'items') AS current_item(restored_item)
    WHERE (before_revision.project_id, before_revision.revision) = (p_project, p_target - 1)
      AND restored_item #>> '{ownership,origin}' = 'agent'
      AND earlier.bindings -> (restored_item ->> 'id') IS DISTINCT FROM target.bindings -> (restored_item ->> 'id')
      AND EXISTS (SELECT FROM jsonb_array_elements(before_revision.snapshot -> 'items') AS prior(item)
          WHERE item ->> 'id' = restored_item ->> 'id'
            AND item -> 'query' IS NOT DISTINCT FROM restored_item -> 'query'
            AND item -> 'primitive' IS NOT DISTINCT FROM restored_item -> 'primitive'
            AND item -> 'provenance' IS NOT DISTINCT FROM restored_item -> 'provenance');

    IF restored IS NOT NULL THEN
        INSERT INTO public.dashboard_revision_suppression_metadata AS metadata(project_id, revision, bindings)
        VALUES (p_project, p_revert, jsonb_strip_nulls(restored))
        ON CONFLICT (project_id, revision) DO UPDATE SET bindings = jsonb_strip_nulls(metadata.bindings || restored);
    END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.dashboard_publish_user_revert(
    p_project bigint, p_expected bigint, p_target bigint, p_snapshot jsonb, p_changes jsonb,
    p_client inet, p_agent text
) RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    actor uuid := nullif(current_setting('bind.user_id', true), '')::uuid;
    organization uuid := nullif(current_setting('bind.org_id', true), '')::uuid;
    published bigint;
BEGIN
    IF NOT public.dashboard_user_can_edit(p_project, actor) THEN
        RAISE EXCEPTION 'dashboard edit denied' USING ERRCODE = '42501';
    END IF;
    published := public.dashboard_publish_revision(
        p_project, p_expected, p_snapshot, 'user', actor::text, 'revert',
        'Reverted dashboard revision ' || p_target::text || '.', p_changes, 0, p_target
    );
    INSERT INTO public.audit_log (
        org_id, project_id, actor_type, actor_id, action, target_type, target_id,
        client_address, user_agent, metadata
    ) VALUES (
        organization, p_project, 'user', actor::text, 'dashboard.revert', 'dashboard_revision',
        p_target::text, p_client, left(p_agent, 1024),
        jsonb_build_object('published_revision', published::text, 'base_revision', p_expected::text)
    );
    PERFORM public.dashboard_capture_reverted_changes(p_project, p_target, published);
    RETURN published;
END;
$$;

CREATE FUNCTION public.dashboard_read_negative_signals(p_project bigint)
RETURNS TABLE(kind text, target text, title text, expires_at_unix bigint)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
    WITH scope AS MATERIALIZED (
        SELECT p_project AS id
        WHERE p_project = public.event_visibility_project()
          AND EXISTS (SELECT FROM public.deletion_read_snapshot(p_project) WHERE decision = 'exclude_records')
    )
    SELECT 'candidate', candidate_key, NULL,
        CASE WHEN isfinite(expires_at) THEN floor(extract(epoch FROM expires_at))::bigint END
    FROM scope JOIN public.dashboard_suppressions ON project_id = scope.id
    WHERE expires_at > statement_timestamp()
    UNION ALL
    SELECT 'archetype', archetype, NULL, floor(extract(epoch FROM expires_at))::bigint
    FROM scope JOIN public.dashboard_archetype_suppressions ON project_id = scope.id
    WHERE expires_at > statement_timestamp()
    UNION ALL
    SELECT 'rename', target_id, title, NULL
    FROM scope JOIN public.dashboard_rename_suppressions ON project_id = scope.id
$$;

-- Keep the existing suggestion reader's nonnullable Unix-seconds wire format.
CREATE OR REPLACE FUNCTION public.dashboard_read_suppressions(p_project bigint)
RETURNS TABLE(candidate_key text, expires_at_unix bigint)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
    SELECT target, coalesce(expires_at_unix, 9223372036854775807)
    FROM public.dashboard_read_negative_signals(p_project)
    WHERE kind = 'candidate'
    ORDER BY target
$$;

REVOKE ALL ON FUNCTION public.dashboard_suppression_nodes(jsonb), public.dashboard_capture_manual_deletions(),
    public.dashboard_capture_reverted_changes(bigint, bigint, bigint),
    public.dashboard_publish_agent_revision(bigint, bigint, uuid, uuid, jsonb, text, jsonb, integer, jsonb),
    public.dashboard_read_negative_signals(bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION
    public.dashboard_publish_agent_revision(bigint, bigint, uuid, uuid, jsonb, text, jsonb, integer, jsonb),
    public.dashboard_read_negative_signals(bigint) TO bind_worker;
