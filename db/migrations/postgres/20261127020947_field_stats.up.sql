-- The revision changes in the same transaction as its source data. A refresh
-- captures it before ClickHouse and locks it only during publication.
CREATE TABLE public.field_stats_sources (
    project_id bigint PRIMARY KEY REFERENCES public.projects (id) ON DELETE CASCADE,
    revision bigint NOT NULL DEFAULT 0 CHECK (revision >= 0)
);

CREATE TABLE public.field_stats_heads (
    project_id bigint NOT NULL REFERENCES public.projects (id) ON DELETE CASCADE,
    event_type_id text NOT NULL,
    cutoff_ns bigint NOT NULL CHECK (cutoff_ns > 0),
    source_revision bigint NOT NULL CHECK (source_revision >= 0),
    deletion_epoch bigint NOT NULL CHECK (deletion_epoch >= 0),
    event_count bigint NOT NULL CHECK (event_count BETWEEN 0 AND 50000000),
    last_seen_ms bigint,
    PRIMARY KEY (project_id, event_type_id),
    CHECK ((event_count = 0) = (last_seen_ms IS NULL))
);

CREATE TABLE public.field_stats (
    project_id bigint NOT NULL,
    event_type_id text NOT NULL,
    field_id text NOT NULL,
    null_rate numeric CHECK (null_rate BETWEEN 0 AND 1),
    distinct_count bigint NOT NULL CHECK (distinct_count >= 0),
    minimum numeric,
    maximum numeric,
    p50 double precision,
    p95 double precision,
    top_values jsonb CHECK (jsonb_typeof(top_values) = 'array' AND jsonb_array_length(top_values) <= 5),
    PRIMARY KEY (project_id, event_type_id, field_id),
    FOREIGN KEY (project_id, event_type_id)
        REFERENCES public.field_stats_heads (project_id, event_type_id) ON DELETE CASCADE,
    CHECK ((minimum IS NULL AND maximum IS NULL AND p50 IS NULL AND p95 IS NULL) OR
        (minimum IS NOT NULL AND maximum IS NOT NULL AND p50 IS NOT NULL AND p95 IS NOT NULL
         AND minimum > '-Infinity'::numeric AND maximum < 'Infinity'::numeric AND minimum <= maximum
         AND p50 > '-Infinity'::double precision AND p95 < 'Infinity'::double precision AND p50 <= p95))
);

CREATE FUNCTION public.field_stats_invalidate_source() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    prior_project bigint;
    next_project bigint;
BEGIN
    IF TG_OP <> 'INSERT' THEN
        prior_project := OLD.project_id;
    END IF;
    IF TG_OP <> 'DELETE' THEN
        next_project := NEW.project_id;
    END IF;
    IF TG_OP = 'UPDATE' AND OLD IS NOT DISTINCT FROM NEW THEN
        RETURN NULL;
    END IF;

    IF TG_OP = 'DELETE' THEN
        UPDATE public.field_stats_sources SET revision = revision + 1 WHERE project_id = prior_project;
        IF NOT FOUND THEN
            BEGIN
                INSERT INTO public.field_stats_sources (project_id, revision) VALUES (prior_project, 1)
                ON CONFLICT (project_id) DO UPDATE SET revision = field_stats_sources.revision + 1;
            EXCEPTION WHEN foreign_key_violation THEN
                -- The project itself is being removed by the same transaction.
                NULL;
            END;
        END IF;
        RETURN NULL;
    END IF;

    INSERT INTO public.field_stats_sources AS source (project_id, revision)
    SELECT DISTINCT project_id, 1 FROM unnest(ARRAY[prior_project, next_project]) AS ids(project_id)
    WHERE project_id IS NOT NULL ORDER BY project_id
    ON CONFLICT (project_id) DO UPDATE SET revision = source.revision + 1;
    RETURN NULL;
END;
$$;

CREATE TRIGGER field_stats_invalidate_source AFTER INSERT OR UPDATE OR DELETE ON public.registry_event_types
    FOR EACH ROW EXECUTE FUNCTION public.field_stats_invalidate_source();
CREATE TRIGGER field_stats_invalidate_source AFTER INSERT OR UPDATE OR DELETE ON public.registry_fields
    FOR EACH ROW EXECUTE FUNCTION public.field_stats_invalidate_source();
CREATE TRIGGER field_stats_invalidate_source AFTER INSERT OR UPDATE OR DELETE ON public.registry_templates
    FOR EACH ROW EXECUTE FUNCTION public.field_stats_invalidate_source();
CREATE TRIGGER field_stats_invalidate_source AFTER INSERT OR UPDATE OR DELETE ON public.registry_parser_specs
    FOR EACH ROW EXECUTE FUNCTION public.field_stats_invalidate_source();
CREATE TRIGGER field_stats_invalidate_source AFTER INSERT OR UPDATE OR DELETE ON public.registry_live_versions
    FOR EACH ROW EXECUTE FUNCTION public.field_stats_invalidate_source();
CREATE TRIGGER field_stats_invalidate_source AFTER INSERT OR UPDATE OR DELETE ON public.registry_project_snapshots
    FOR EACH ROW EXECUTE FUNCTION public.field_stats_invalidate_source();
CREATE TRIGGER field_stats_invalidate_source AFTER INSERT OR UPDATE OR DELETE ON public.event_generations
    FOR EACH ROW EXECUTE FUNCTION public.field_stats_invalidate_source();
CREATE TRIGGER field_stats_invalidate_source AFTER INSERT OR UPDATE OR DELETE ON public.event_generation_members
    FOR EACH ROW EXECUTE FUNCTION public.field_stats_invalidate_source();

CREATE FUNCTION public.field_stats_purge_top_values() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
BEGIN
    UPDATE public.field_stats SET top_values = NULL
    WHERE (project_id, event_type_id, field_id) = (OLD.project_id, OLD.event_type_id, OLD.id)
      AND top_values IS NOT NULL;
    RETURN NULL;
END;
$$;

-- Trigger names order the source lock before the cached-row update.
CREATE TRIGGER field_stats_purge_top_values AFTER UPDATE OF pii_class, retired_at ON public.registry_fields
    FOR EACH ROW WHEN (OLD.pii_class IS DISTINCT FROM NEW.pii_class OR OLD.retired_at IS DISTINCT FROM NEW.retired_at)
    EXECUTE FUNCTION public.field_stats_purge_top_values();
CREATE TRIGGER field_stats_purge_removed_field AFTER DELETE ON public.registry_fields
    FOR EACH ROW EXECUTE FUNCTION public.field_stats_purge_top_values();

CREATE FUNCTION public.field_stats_revision(p_project bigint) RETURNS bigint
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
AS $$
    SELECT coalesce(
        (SELECT revision FROM public.field_stats_sources WHERE project_id = p_project), 0)
    WHERE p_project = public.event_visibility_project()
$$;

CREATE FUNCTION public.publish_field_stats(
    p_project bigint, p_event text, p_cutoff_ns bigint, p_revision bigint, p_epoch bigint,
    p_fields jsonb, p_result jsonb
) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    revision_now bigint;
    prior public.field_stats_heads%ROWTYPE;
    volume bigint;
    item record;
    nulls bigint;
    distinct_values bigint;
    percentiles jsonb;
BEGIN
    IF p_project IS NULL OR p_project IS DISTINCT FROM public.event_visibility_project() THEN
        RAISE EXCEPTION 'field statistics require matching project and organization scopes' USING ERRCODE = '42501';
    END IF;
    IF p_cutoff_ns IS NULL OR p_cutoff_ns <= 0 OR p_epoch IS NULL OR p_epoch < 0 THEN
        RAISE EXCEPTION 'invalid field statistics cutoff or deletion epoch' USING ERRCODE = '22023';
    END IF;

    INSERT INTO public.field_stats_sources (project_id) VALUES (p_project) ON CONFLICT DO NOTHING;
    SELECT revision INTO STRICT revision_now FROM public.field_stats_sources WHERE project_id = p_project FOR UPDATE;
    IF p_revision IS DISTINCT FROM revision_now THEN
        RETURN 'superseded';
    END IF;

    SELECT * INTO prior FROM public.field_stats_heads WHERE (project_id, event_type_id) = (p_project, p_event);
    IF FOUND THEN
        IF prior.cutoff_ns > p_cutoff_ns OR prior.deletion_epoch > p_epoch THEN
            RETURN 'superseded';
        END IF;
        IF (prior.cutoff_ns, prior.source_revision, prior.deletion_epoch) = (p_cutoff_ns, p_revision, p_epoch) THEN
            RETURN 'current';
        END IF;
    END IF;

    IF NOT EXISTS (SELECT FROM public.registry_event_types WHERE (project_id, id) = (p_project, p_event))
        OR p_fields IS DISTINCT FROM (
            SELECT coalesce(jsonb_agg(id ORDER BY id COLLATE "C"), '[]'::jsonb)
            FROM public.registry_fields
            WHERE (project_id, event_type_id) = (p_project, p_event) AND retired_at IS NULL
        )
        OR NOT coalesce(p_result ?& ARRAY['event_count', 'last_seen_ms'], false)
    THEN
        RAISE EXCEPTION 'field statistics require the complete live event inventory and aggregate' USING ERRCODE = '22023';
    END IF;

    volume := (p_result->>'event_count')::bigint;
    INSERT INTO public.field_stats_heads
        VALUES (p_project, p_event, p_cutoff_ns, p_revision, p_epoch, volume, (p_result->>'last_seen_ms')::bigint)
    ON CONFLICT (project_id, event_type_id) DO UPDATE SET
        cutoff_ns = EXCLUDED.cutoff_ns, source_revision = EXCLUDED.source_revision,
        deletion_epoch = EXCLUDED.deletion_epoch, event_count = EXCLUDED.event_count,
        last_seen_ms = EXCLUDED.last_seen_ms;

    DELETE FROM public.field_stats WHERE (project_id, event_type_id) = (p_project, p_event);
    FOR item IN
        SELECT f.id, f.pii_class, f.field_type IN ('int', 'float') AS is_numeric,
            'f' || (i.ordinality - 1) AS prefix
        FROM jsonb_array_elements_text(p_fields) WITH ORDINALITY AS i(id, ordinality)
        JOIN public.registry_fields AS f
          ON (f.project_id, f.event_type_id, f.id) = (p_project, p_event, i.id)
    LOOP
        nulls := (p_result->>(item.prefix || '_nulls'))::bigint;
        distinct_values := (p_result->>(item.prefix || '_cardinality'))::bigint;
        percentiles := p_result->(item.prefix || '_percentiles');
        IF nulls IS NULL OR nulls NOT BETWEEN 0 AND volume OR distinct_values IS NULL
            OR (nulls = volume) <> (distinct_values = 0)
            OR (item.is_numeric AND (
                NOT (p_result ?& ARRAY[item.prefix || '_minimum', item.prefix || '_maximum'])
                OR jsonb_typeof(percentiles) IS DISTINCT FROM 'array'
                OR jsonb_array_length(percentiles) <> 2
                OR ((p_result->>(item.prefix || '_minimum')) IS NULL) <> (nulls = volume)
            ))
            OR (item.pii_class = 'none' AND
                jsonb_typeof(p_result->(item.prefix || '_top')) IS DISTINCT FROM 'array')
        THEN
            RAISE EXCEPTION 'field statistics response has missing or invalid field metrics' USING ERRCODE = '22023';
        END IF;

        INSERT INTO public.field_stats VALUES (
            p_project, p_event, item.id,
            nulls::numeric / nullif(volume, 0),
            distinct_values,
            CASE WHEN item.is_numeric THEN (p_result->>(item.prefix || '_minimum'))::numeric END,
            CASE WHEN item.is_numeric THEN (p_result->>(item.prefix || '_maximum'))::numeric END,
            CASE WHEN item.is_numeric THEN (percentiles->>0)::double precision END,
            CASE WHEN item.is_numeric THEN (percentiles->>1)::double precision END,
            CASE WHEN item.pii_class = 'none' THEN p_result->(item.prefix || '_top') END
        );
    END LOOP;
    RETURN 'published';
END;
$$;

-- Callers resolve the current deletion epoch in the same transaction as this
-- read. The worker has no direct SELECT privilege on the cached payloads.
CREATE FUNCTION public.read_field_stats(p_project bigint, p_event text, p_epoch bigint) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
AS $$
    SELECT jsonb_build_object(
        'cutoff_ns', head.cutoff_ns::text, 'event_count', head.event_count,
        'last_seen_ms', head.last_seen_ms, 'fields', (
            SELECT coalesce(jsonb_object_agg(stats.field_id, jsonb_build_object(
                'null_rate', stats.null_rate, 'distinct_count', stats.distinct_count,
                'minimum', stats.minimum::text, 'maximum', stats.maximum::text, 'p50', stats.p50, 'p95', stats.p95,
                'top_values', CASE WHEN field.pii_class = 'none' THEN stats.top_values END
            )), '{}'::jsonb)
            FROM public.field_stats AS stats
            JOIN public.registry_fields AS field
              ON (field.project_id, field.event_type_id, field.id) = (stats.project_id, stats.event_type_id, stats.field_id)
             AND field.retired_at IS NULL
            WHERE (stats.project_id, stats.event_type_id) = (head.project_id, head.event_type_id)
        )
    )
    FROM public.field_stats_heads AS head
    WHERE (head.project_id, head.event_type_id, head.deletion_epoch) = (p_project, p_event, p_epoch)
      AND head.source_revision = public.field_stats_revision(p_project)
$$;

REVOKE ALL ON FUNCTION public.field_stats_invalidate_source(), public.field_stats_purge_top_values(),
    public.field_stats_revision(bigint), public.publish_field_stats(bigint, text, bigint, bigint, bigint, jsonb, jsonb),
    public.read_field_stats(bigint, text, bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.field_stats_revision(bigint),
    public.publish_field_stats(bigint, text, bigint, bigint, bigint, jsonb, jsonb),
    public.read_field_stats(bigint, text, bigint) TO bind_worker;
