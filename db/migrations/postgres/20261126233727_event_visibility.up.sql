CREATE DOMAIN public.event_rec_seq AS numeric
    CHECK (VALUE BETWEEN 0 AND 18446744073709551615 AND scale(VALUE) = 0);

CREATE DOMAIN public.event_rollup_minute AS timestamptz
    CHECK (VALUE BETWEEN '1970-01-01 00:00:00+00' AND '2106-02-07 06:28:00+00'
        AND VALUE = date_trunc('minute', VALUE, 'UTC'));

CREATE TABLE public.event_generations (
    project_id bigint NOT NULL REFERENCES public.projects (id) ON DELETE CASCADE,
    generation bigint GENERATED ALWAYS AS IDENTITY (MAXVALUE 4294967295),
    request_id uuid NOT NULL,
    template_id text NOT NULL,
    parser_version bigint NOT NULL,
    snapshot_version bigint NOT NULL,
    published boolean NOT NULL DEFAULT false,
    PRIMARY KEY (project_id, generation),
    UNIQUE (project_id, request_id),
    FOREIGN KEY (project_id, template_id, parser_version)
        REFERENCES public.registry_parser_specs (project_id, template_id, version) DEFERRABLE INITIALLY DEFERRED,
    FOREIGN KEY (project_id, snapshot_version)
        REFERENCES public.registry_project_snapshots (project_id, snapshot_version) DEFERRABLE INITIALLY DEFERRED
);

CREATE UNIQUE INDEX event_generations_one_pending
    ON public.event_generations (project_id, template_id) WHERE NOT published;

CREATE TYPE public.event_correction_member AS (
    rec_seq public.event_rec_seq,
    old_generation bigint,
    old_parser_version bigint,
    old_env text,
    old_minute public.event_rollup_minute,
    new_env text,
    new_minute public.event_rollup_minute
);

CREATE TABLE public.event_generation_members (
    project_id bigint NOT NULL,
    generation bigint NOT NULL,
    rec_seq public.event_rec_seq NOT NULL,
    old_generation bigint CHECK (old_generation BETWEEN 0 AND 4294967295),
    old_parser_version bigint CHECK (old_parser_version BETWEEN 1 AND 4294967295),
    old_env text,
    old_minute public.event_rollup_minute,
    new_env text NOT NULL,
    new_minute public.event_rollup_minute NOT NULL,
    PRIMARY KEY (project_id, generation, rec_seq),
    FOREIGN KEY (project_id, generation)
        REFERENCES public.event_generations (project_id, generation) ON DELETE CASCADE,
    CHECK (num_nonnulls(old_generation, old_parser_version, old_env, old_minute) IN (0, 4))
);

CREATE INDEX event_generation_members_record
    ON public.event_generation_members (project_id, rec_seq, generation DESC);

CREATE SEQUENCE public.rollup_dirty_revision AS bigint NO CYCLE;

CREATE TABLE public.rollup_dirty (
    project_id bigint NOT NULL REFERENCES public.projects (id) ON DELETE CASCADE,
    event_id bigint NOT NULL CHECK (event_id > 0),
    env text NOT NULL,
    minute public.event_rollup_minute NOT NULL,
    revision bigint NOT NULL DEFAULT nextval('public.rollup_dirty_revision'::regclass),
    PRIMARY KEY (project_id, event_id, env, minute)
);

CREATE FUNCTION public.event_visibility_project() RETURNS bigint
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
AS $$
    SELECT id FROM public.projects
    WHERE id = nullif(current_setting('bind.project_id', true), '')::bigint
      AND org_id = nullif(current_setting('bind.org_id', true), '')::uuid
$$;

ALTER TABLE public.event_generations ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.event_generations FORCE ROW LEVEL SECURITY;
CREATE POLICY event_generations_scope ON public.event_generations
    USING (project_id = (SELECT public.event_visibility_project()));

ALTER TABLE public.event_generation_members ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.event_generation_members FORCE ROW LEVEL SECURITY;
CREATE POLICY event_generation_members_scope ON public.event_generation_members
    USING (project_id = (SELECT public.event_visibility_project()));

ALTER TABLE public.rollup_dirty ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.rollup_dirty FORCE ROW LEVEL SECURITY;
CREATE POLICY rollup_dirty_scope ON public.rollup_dirty
    USING (project_id = (SELECT public.event_visibility_project()));

CREATE VIEW public.event_pending_generations WITH (security_barrier = true) AS
    SELECT project_id, generation FROM public.event_generations
    WHERE project_id = (SELECT public.event_visibility_project()) AND NOT published;

CREATE VIEW public.event_published_members WITH (security_barrier = true) AS
    SELECT gen.project_id, tpl.storage_id AS template_id, gen.parser_version, gen.generation,
           member.rec_seq, member.old_generation, member.old_parser_version
    FROM public.event_generations AS gen
    JOIN public.event_generation_members AS member USING (project_id, generation)
    JOIN public.registry_templates AS tpl
        ON (tpl.project_id, tpl.id) = (gen.project_id, gen.template_id)
    WHERE gen.project_id = (SELECT public.event_visibility_project()) AND gen.published;

CREATE FUNCTION public.event_lock_visibility_project(p_project bigint) RETURNS void
LANGUAGE plpgsql SET search_path = pg_catalog
AS $$
BEGIN
    IF current_setting('transaction_isolation') <> 'read committed' THEN
        RAISE EXCEPTION 'event corrections require READ COMMITTED transactions'
            USING ERRCODE = '25000';
    END IF;
    -- Serialize changes to the same record even when proposed by different templates.
    PERFORM id FROM public.projects
    WHERE id = p_project AND id = nullif(current_setting('bind.project_id', true), '')::bigint
      AND org_id = nullif(current_setting('bind.org_id', true), '')::uuid
    FOR NO KEY UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'event visibility requires matching project and organization scopes'
            USING ERRCODE = '42501';
    END IF;
END;
$$;

CREATE FUNCTION public.event_check_correction_sources(p_project bigint, p_generation bigint) RETURNS void
LANGUAGE plpgsql SET search_path = pg_catalog
AS $$
BEGIN
    IF EXISTS (
        SELECT
        FROM public.event_generations AS gen
        JOIN public.event_generation_members AS member USING (project_id, generation)
        LEFT JOIN LATERAL (
            SELECT prior.template_id, prior.parser_version, prior.published, previous.generation,
                   previous.new_env, previous.new_minute
            FROM public.event_generation_members AS previous
            JOIN public.event_generations AS prior USING (project_id, generation)
            WHERE previous.project_id = gen.project_id AND previous.rec_seq = member.rec_seq
                AND previous.generation <> gen.generation
            ORDER BY previous.generation DESC
            LIMIT 1
        ) AS head ON true
        WHERE (gen.project_id, gen.generation) = (p_project, p_generation)
            AND (
                member.old_parser_version >= gen.parser_version
                OR CASE
                    WHEN head.generation IS NOT NULL THEN
                        NOT head.published OR head.template_id <> gen.template_id
                        OR (member.old_generation, member.old_parser_version,
                            member.old_env, member.old_minute)
                           IS DISTINCT FROM
                           (head.generation, head.parser_version, head.new_env, head.new_minute)
                    WHEN member.old_generation IS NULL THEN false
                    WHEN member.old_generation = 0 THEN NOT EXISTS (
                        SELECT FROM public.registry_parser_specs AS spec
                        WHERE (spec.project_id, spec.template_id, spec.version)
                            = (gen.project_id, gen.template_id, member.old_parser_version)
                    )
                    ELSE true
                END
            )
    ) THEN
        RAISE EXCEPTION 'event correction source differs from the eligible prior event'
            USING ERRCODE = '22023';
    END IF;
END;
$$;

CREATE FUNCTION public.event_open_generation(
    p_project bigint, p_template text, p_version bigint, p_snapshot bigint,
    p_request uuid, p_members jsonb
) RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog SET TimeZone = 'UTC'
AS $$
DECLARE
    opened public.event_generations%ROWTYPE;
BEGIN
    PERFORM public.event_lock_visibility_project(p_project);
    IF p_request IS NULL OR jsonb_typeof(p_members) IS DISTINCT FROM 'array' THEN
        RAISE EXCEPTION 'event correction requires a request ID and member array' USING ERRCODE = '22023';
    END IF;

    SELECT * INTO opened FROM public.event_generations
    WHERE project_id = p_project AND request_id = p_request;
    IF FOUND THEN
        IF (opened.template_id, opened.parser_version, opened.snapshot_version)
            IS DISTINCT FROM (p_template, p_version, p_snapshot)
            OR jsonb_array_length(p_members) <> (
                SELECT count(*) FROM public.event_generation_members
                WHERE (project_id, generation) = (p_project, opened.generation)
            ) OR EXISTS (
                SELECT * FROM jsonb_populate_recordset(NULL::public.event_correction_member, p_members)
                EXCEPT ALL
                SELECT rec_seq, old_generation, old_parser_version, old_env, old_minute, new_env, new_minute
                FROM public.event_generation_members
                WHERE (project_id, generation) = (p_project, opened.generation)
            )
        THEN
            RAISE EXCEPTION 'event correction retry differs from its pinned manifest' USING ERRCODE = '22023';
        END IF;
        RETURN opened.generation;
    END IF;

    IF NOT EXISTS (
        SELECT
        FROM public.registry_live_versions AS live
        JOIN public.registry_parser_specs AS spec
            ON (spec.project_id, spec.template_id, spec.version)
             = (live.project_id, live.template_id, live.parser_version)
        WHERE (live.project_id, live.template_id, live.parser_version, live.published_snapshot_version)
            = (p_project, p_template, p_version, p_snapshot)
            AND spec.valid_from_commit IS NULL
    ) THEN
        RAISE EXCEPTION 'event correction requires a published first or corrected parser spec'
            USING ERRCODE = '22023';
    END IF;

    INSERT INTO public.event_generations (project_id, request_id, template_id, parser_version, snapshot_version)
    VALUES (p_project, p_request, p_template, p_version, p_snapshot)
    RETURNING * INTO opened;

    INSERT INTO public.event_generation_members
    SELECT p_project, opened.generation, member.*
    FROM jsonb_populate_recordset(NULL::public.event_correction_member, p_members) AS member;

    PERFORM public.event_check_correction_sources(p_project, opened.generation);
    RETURN opened.generation;
END;
$$;

CREATE FUNCTION public.event_publish_generation(p_project bigint, p_generation bigint, p_observed jsonb)
RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog SET TimeZone = 'UTC'
AS $$
DECLARE
    pending boolean;
    storage_event bigint;
    storage_template bigint;
    target_version bigint;
BEGIN
    PERFORM public.event_lock_visibility_project(p_project);

    SELECT NOT gen.published, evt.storage_id, tpl.storage_id, gen.parser_version
    INTO pending, storage_event, storage_template, target_version
    FROM public.event_generations AS gen
    JOIN public.registry_templates AS tpl ON (tpl.project_id, tpl.id) = (gen.project_id, gen.template_id)
    JOIN public.registry_event_types AS evt ON (evt.project_id, evt.id) = (tpl.project_id, tpl.event_type_id)
    WHERE (gen.project_id, gen.generation) = (p_project, p_generation);
    IF NOT FOUND THEN
        RAISE EXCEPTION 'event correction generation does not exist in this project' USING ERRCODE = 'P0002';
    END IF;

    IF jsonb_typeof(p_observed) IS DISTINCT FROM 'array'
        OR jsonb_array_length(p_observed) <> (
            SELECT count(*) FROM public.event_generation_members
            WHERE (project_id, generation) = (p_project, p_generation)
        ) OR EXISTS (
            SELECT project_id, event_id, template_id, parser_version, gen, edge,
                   rec_seq::public.event_rec_seq, env, minute::public.event_rollup_minute
            FROM jsonb_to_recordset(p_observed) AS row(
                project_id bigint, event_id bigint, template_id bigint, parser_version bigint,
                gen bigint, edge integer, rec_seq numeric, env text, minute timestamptz
            )
            EXCEPT ALL
            SELECT p_project, storage_event, storage_template, target_version, p_generation, 0,
                   rec_seq, new_env, new_minute
            FROM public.event_generation_members
            WHERE (project_id, generation) = (p_project, p_generation)
        )
    THEN
        RAISE EXCEPTION 'observed event generation differs from its pinned manifest' USING ERRCODE = '22023';
    END IF;
    IF NOT pending THEN
        RETURN false;
    END IF;

    PERFORM public.event_check_correction_sources(p_project, p_generation);

    INSERT INTO public.rollup_dirty (project_id, event_id, env, minute)
    SELECT p_project, storage_event, bucket.env, bucket.minute
    FROM (
        SELECT old_env AS env, old_minute AS minute FROM public.event_generation_members
        WHERE (project_id, generation) = (p_project, p_generation) AND old_generation IS NOT NULL
        UNION
        SELECT new_env, new_minute FROM public.event_generation_members
        WHERE (project_id, generation) = (p_project, p_generation)
    ) AS bucket
    ORDER BY bucket.env, bucket.minute
    ON CONFLICT (project_id, event_id, env, minute)
    DO UPDATE SET revision = EXCLUDED.revision;

    UPDATE public.event_generations SET published = true
    WHERE (project_id, generation) = (p_project, p_generation);
    RETURN true;
END;
$$;

CREATE FUNCTION public.event_claim_rollup_refresh(
    p_project bigint, p_event bigint, p_env text, p_minute public.event_rollup_minute, p_revision bigint
) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
BEGIN
    IF p_project IS NULL OR p_project IS DISTINCT FROM public.event_visibility_project() THEN
        RAISE EXCEPTION 'rollup refresh requires matching project and organization scopes'
            USING ERRCODE = '42501';
    END IF;

    -- The deletion stays private and holds the bucket lock until the caller commits its refresh.
    DELETE FROM public.rollup_dirty
    WHERE (project_id, event_id, env, minute, revision) = (p_project, p_event, p_env, p_minute, p_revision);
    RETURN FOUND;
END;
$$;

REVOKE ALL ON FUNCTION public.event_visibility_project(),
    public.event_lock_visibility_project(bigint), public.event_check_correction_sources(bigint, bigint),
    public.event_open_generation(bigint, text, bigint, bigint, uuid, jsonb),
    public.event_publish_generation(bigint, bigint, jsonb),
    public.event_claim_rollup_refresh(bigint, bigint, text, public.event_rollup_minute, bigint) FROM PUBLIC;

GRANT SELECT ON public.event_pending_generations, public.event_published_members, public.rollup_dirty
    TO bind_api, bind_worker;
GRANT SELECT ON public.event_generations, public.event_generation_members TO bind_worker;
GRANT EXECUTE ON FUNCTION public.event_visibility_project() TO bind_api, bind_worker;
GRANT EXECUTE ON FUNCTION public.event_open_generation(bigint, text, bigint, bigint, uuid, jsonb),
    public.event_publish_generation(bigint, bigint, jsonb),
    public.event_claim_rollup_refresh(bigint, bigint, text, public.event_rollup_minute, bigint) TO bind_worker;
