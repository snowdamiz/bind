CREATE TABLE public.event_fill_generations (
    project_id bigint NOT NULL,
    generation bigint NOT NULL,
    frontier public.event_rec_seq NOT NULL,
    PRIMARY KEY (project_id, generation),
    FOREIGN KEY (project_id, generation)
        REFERENCES public.event_generations (project_id, generation) ON DELETE CASCADE
);

CREATE TABLE public.event_fill_chunks (
    project_id bigint NOT NULL,
    generation bigint NOT NULL,
    day date NOT NULL,
    source_ref text NOT NULL CHECK (btrim(source_ref) <> ''),
    source_sha256 text NOT NULL CHECK (source_sha256 COLLATE "C" ~ '^[0-9a-f]{64}$'),
    PRIMARY KEY (project_id, generation, day),
    FOREIGN KEY (project_id, generation)
        REFERENCES public.event_fill_generations (project_id, generation) ON DELETE CASCADE
);

CREATE TABLE public.event_fill_attempts (
    project_id bigint NOT NULL,
    generation bigint NOT NULL,
    day date NOT NULL,
    attempt_id uuid PRIMARY KEY,
    write_target text NOT NULL CHECK (btrim(write_target) <> ''),
    state text NOT NULL DEFAULT 'open' CHECK (state IN ('open', 'drained', 'complete', 'reset')),
    drain_evidence text CHECK (btrim(drain_evidence) <> ''),
    CHECK ((state = 'drained') = (drain_evidence IS NOT NULL)),
    FOREIGN KEY (project_id, generation, day)
        REFERENCES public.event_fill_chunks (project_id, generation, day) ON DELETE CASCADE
);

CREATE UNIQUE INDEX event_fill_attempts_current
    ON public.event_fill_attempts (project_id, generation, day)
    WHERE state IN ('open', 'complete');

CREATE INDEX event_fill_attempts_history
    ON public.event_fill_attempts (project_id, generation, day);

ALTER TABLE public.event_fill_generations ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.event_fill_generations FORCE ROW LEVEL SECURITY;
CREATE POLICY event_fill_generations_scope ON public.event_fill_generations
    USING (project_id = (SELECT public.event_visibility_project()));

ALTER TABLE public.event_fill_chunks ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.event_fill_chunks FORCE ROW LEVEL SECURITY;
CREATE POLICY event_fill_chunks_scope ON public.event_fill_chunks
    USING (project_id = (SELECT public.event_visibility_project()));

ALTER TABLE public.event_fill_attempts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.event_fill_attempts FORCE ROW LEVEL SECURITY;
CREATE POLICY event_fill_attempts_scope ON public.event_fill_attempts
    USING (project_id = (SELECT public.event_visibility_project()));

CREATE FUNCTION public.event_open_fill(
    p_project bigint, p_template text, p_version bigint, p_snapshot bigint, p_request uuid,
    p_frontier public.event_rec_seq, p_chunks jsonb, p_members jsonb
) RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog SET TimeZone = 'UTC'
AS $$
DECLARE
    fill_generation bigint;
    existing_request boolean;
BEGIN
    PERFORM public.event_lock_visibility_project(p_project);
    existing_request := EXISTS (
        SELECT FROM public.event_generations
        WHERE project_id = p_project AND request_id = p_request
    );
    fill_generation := public.event_open_generation(
        p_project, p_template, p_version, p_snapshot, p_request, p_members
    );

    IF p_frontier IS NULL OR jsonb_typeof(p_chunks) IS DISTINCT FROM 'array' THEN
        RAISE EXCEPTION 'event fill requires an exclusive frontier and a source chunk array'
            USING ERRCODE = '22023';
    END IF;

    IF existing_request THEN
        IF NOT EXISTS (
            SELECT FROM public.event_fill_generations
            WHERE (project_id, generation, frontier) = (p_project, fill_generation, p_frontier)
        ) OR jsonb_array_length(p_chunks) <> (
            SELECT count(*) FROM public.event_fill_chunks
            WHERE (project_id, generation) = (p_project, fill_generation)
        ) OR EXISTS (
            SELECT * FROM jsonb_to_recordset(p_chunks) AS chunk(day date, source_ref text, source_sha256 text)
            EXCEPT ALL
            SELECT day, source_ref, source_sha256 FROM public.event_fill_chunks
            WHERE (project_id, generation) = (p_project, fill_generation)
        ) THEN
            RAISE EXCEPTION 'event fill retry differs from its pinned sources or frontier'
                USING ERRCODE = '22023';
        END IF;
        RETURN fill_generation;
    END IF;

    INSERT INTO public.event_fill_generations VALUES (p_project, fill_generation, p_frontier);
    INSERT INTO public.event_fill_chunks (project_id, generation, day, source_ref, source_sha256)
    SELECT p_project, fill_generation, day, source_ref, source_sha256
    FROM jsonb_to_recordset(p_chunks) AS chunk(day date, source_ref text, source_sha256 text);

    IF EXISTS (
        SELECT FROM public.event_generation_members
        WHERE (project_id, generation) = (p_project, fill_generation) AND rec_seq >= p_frontier
    ) OR EXISTS (
        WITH member_days AS (
            SELECT DISTINCT (new_minute AT TIME ZONE 'UTC')::date AS day
            FROM public.event_generation_members WHERE (project_id, generation) = (p_project, fill_generation)
        ), chunk_days AS (
            SELECT day FROM public.event_fill_chunks
            WHERE (project_id, generation) = (p_project, fill_generation)
        )
        SELECT FROM member_days FULL JOIN chunk_days USING (day)
        WHERE member_days.day IS NULL OR chunk_days.day IS NULL
    ) THEN
        RAISE EXCEPTION 'event fill sources must cover exactly the member days below the frontier'
            USING ERRCODE = '22023';
    END IF;
    RETURN fill_generation;
END;
$$;

CREATE FUNCTION public.event_begin_fill_chunk(
    p_project bigint, p_generation bigint, p_day date, p_attempt uuid, p_write_target text
) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
BEGIN
    PERFORM public.event_lock_visibility_project(p_project);
    IF NOT EXISTS (
        SELECT FROM public.event_fill_chunks JOIN public.event_generations USING (project_id, generation)
        WHERE (project_id, generation, day) = (p_project, p_generation, p_day) AND NOT published
    ) THEN
        RAISE EXCEPTION 'event fill chunk must belong to a pending generation' USING ERRCODE = '22023';
    END IF;

    IF EXISTS (
        SELECT FROM public.event_fill_attempts
        WHERE (project_id, generation, day) = (p_project, p_generation, p_day)
            AND (state = 'complete' OR attempt_id = p_attempt)
    ) THEN
        RETURN false;
    END IF;
    IF EXISTS (
        SELECT FROM public.event_fill_attempts
        WHERE (project_id, generation, day) = (p_project, p_generation, p_day) AND state = 'open'
    ) THEN
        RAISE EXCEPTION 'event fill previous attempt must drain before retry' USING ERRCODE = '55000';
    END IF;

    INSERT INTO public.event_fill_attempts (project_id, generation, day, attempt_id, write_target)
    VALUES (p_project, p_generation, p_day, p_attempt, p_write_target);
    RETURN true;
END;
$$;

CREATE FUNCTION public.event_drain_fill_chunk(
    p_project bigint, p_generation bigint, p_day date, p_attempt uuid, p_evidence text
) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
BEGIN
    PERFORM public.event_lock_visibility_project(p_project);
    UPDATE public.event_fill_attempts SET state = 'drained', drain_evidence = p_evidence
    WHERE (project_id, generation, day, attempt_id) = (p_project, p_generation, p_day, p_attempt)
        AND state = 'open';
    RETURN FOUND;
END;
$$;

CREATE FUNCTION public.event_complete_fill_chunk(
    p_project bigint, p_generation bigint, p_day date, p_attempt uuid, p_observed jsonb
) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog SET TimeZone = 'UTC'
AS $$
DECLARE
    attempt_state text;
    storage_event bigint;
    storage_template bigint;
    target_version bigint;
BEGIN
    PERFORM public.event_lock_visibility_project(p_project);
    SELECT attempt.state, evt.storage_id, tpl.storage_id, gen.parser_version
    INTO attempt_state, storage_event, storage_template, target_version
    FROM public.event_fill_attempts AS attempt
    JOIN public.event_generations AS gen USING (project_id, generation)
    JOIN public.registry_templates AS tpl ON (tpl.project_id, tpl.id) = (gen.project_id, gen.template_id)
    JOIN public.registry_event_types AS evt ON (evt.project_id, evt.id) = (tpl.project_id, tpl.event_type_id)
    WHERE (attempt.project_id, attempt.generation, attempt.day, attempt.attempt_id)
        = (p_project, p_generation, p_day, p_attempt);
    IF attempt_state = 'complete' THEN
        RETURN false;
    END IF;
    IF attempt_state IS DISTINCT FROM 'open' THEN
        RAISE EXCEPTION 'event fill completion requires the open attempt' USING ERRCODE = '55000';
    END IF;

    IF jsonb_typeof(p_observed) IS DISTINCT FROM 'array' THEN
        RAISE EXCEPTION 'event fill completion requires an observed row array' USING ERRCODE = '22023';
    END IF;
    IF jsonb_array_length(p_observed) <> (
        SELECT count(*) FROM public.event_generation_members
        WHERE (project_id, generation) = (p_project, p_generation)
            AND new_minute >= (p_day::timestamp AT TIME ZONE 'UTC')
            AND new_minute < ((p_day + 1)::timestamp AT TIME ZONE 'UTC')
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
            AND new_minute >= (p_day::timestamp AT TIME ZONE 'UTC')
            AND new_minute < ((p_day + 1)::timestamp AT TIME ZONE 'UTC')
    ) THEN
        RAISE EXCEPTION 'observed event fill chunk differs from its pinned membership'
            USING ERRCODE = '22023';
    END IF;

    UPDATE public.event_fill_attempts SET state = 'complete'
    WHERE (project_id, generation, day, attempt_id) = (p_project, p_generation, p_day, p_attempt);
    RETURN true;
END;
$$;

CREATE FUNCTION public.event_reset_fill_chunks(p_project bigint, p_generation bigint) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
BEGIN
    PERFORM public.event_lock_visibility_project(p_project);
    IF NOT EXISTS (
        SELECT FROM public.event_fill_generations JOIN public.event_generations USING (project_id, generation)
        WHERE (project_id, generation) = (p_project, p_generation) AND NOT published
    ) OR EXISTS (
        SELECT FROM public.event_fill_attempts
        WHERE (project_id, generation) = (p_project, p_generation) AND state = 'open'
    ) THEN
        RAISE EXCEPTION 'event fill reset requires a pending generation with no open attempts'
            USING ERRCODE = '55000';
    END IF;

    UPDATE public.event_fill_attempts SET state = 'reset'
    WHERE (project_id, generation) = (p_project, p_generation) AND state = 'complete';
END;
$$;

CREATE FUNCTION public.event_require_fill_completion() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog
AS $$
BEGIN
    IF EXISTS (
        SELECT FROM public.event_fill_chunks AS chunk
        WHERE (chunk.project_id, chunk.generation) = (NEW.project_id, NEW.generation)
            AND NOT EXISTS (
                SELECT FROM public.event_fill_attempts AS attempt
                WHERE (attempt.project_id, attempt.generation, attempt.day)
                    = (chunk.project_id, chunk.generation, chunk.day) AND attempt.state = 'complete'
            )
    ) THEN
        RAISE EXCEPTION 'event fill publication requires all day completion marks' USING ERRCODE = '55000';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER event_require_fill_completion BEFORE UPDATE OF published ON public.event_generations
    FOR EACH ROW WHEN (NOT OLD.published AND NEW.published)
    EXECUTE FUNCTION public.event_require_fill_completion();

REVOKE ALL ON FUNCTION
    public.event_open_fill(bigint, text, bigint, bigint, uuid, public.event_rec_seq, jsonb, jsonb),
    public.event_begin_fill_chunk(bigint, bigint, date, uuid, text),
    public.event_drain_fill_chunk(bigint, bigint, date, uuid, text),
    public.event_complete_fill_chunk(bigint, bigint, date, uuid, jsonb),
    public.event_reset_fill_chunks(bigint, bigint),
    public.event_require_fill_completion() FROM PUBLIC;

GRANT SELECT ON public.event_fill_generations, public.event_fill_chunks, public.event_fill_attempts TO bind_worker;
GRANT EXECUTE ON FUNCTION
    public.event_open_fill(bigint, text, bigint, bigint, uuid, public.event_rec_seq, jsonb, jsonb),
    public.event_begin_fill_chunk(bigint, bigint, date, uuid, text),
    public.event_drain_fill_chunk(bigint, bigint, date, uuid, text),
    public.event_complete_fill_chunk(bigint, bigint, date, uuid, jsonb),
    public.event_reset_fill_chunks(bigint, bigint) TO bind_worker;
