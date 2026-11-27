-- Keep deletion authority outside the project-row cascade. Restore procedures
-- must retain the current journal while restoring project data.
CREATE TABLE public.deletion_project_epochs (
    project_id bigint PRIMARY KEY CHECK (project_id BETWEEN 1 AND 4294967295),
    org_id uuid NOT NULL,
    epoch bigint NOT NULL DEFAULT 0 CHECK (epoch >= 0)
);

CREATE TABLE public.deletion_requests (
    project_id bigint REFERENCES public.deletion_project_epochs (project_id) NOT NULL,
    request_id uuid NOT NULL,
    epoch bigint NOT NULL CHECK (epoch > 0),
    selector jsonb NOT NULL,
    kind text GENERATED ALWAYS AS (selector ->> 'kind') STORED NOT NULL
        CHECK (kind IN ('project', 'record_ids', 'actor', 'field')),
    requested_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (project_id, request_id),
    UNIQUE (project_id, epoch)
);

CREATE TABLE public.deletion_request_records (
    project_id bigint NOT NULL,
    request_id uuid NOT NULL,
    rec_seq public.event_rec_seq NOT NULL,
    PRIMARY KEY (project_id, request_id, rec_seq),
    FOREIGN KEY (project_id, request_id) REFERENCES public.deletion_requests (project_id, request_id)
);

CREATE INDEX deletion_requests_kind_idx ON public.deletion_requests (project_id, kind);
CREATE INDEX deletion_request_records_scope_idx ON public.deletion_request_records (project_id, rec_seq);

-- The migration transaction holds the projects lock during the owner-only
-- backfill and restores FORCE before other sessions can access the table.
ALTER TABLE public.projects NO FORCE ROW LEVEL SECURITY;
INSERT INTO public.deletion_project_epochs (project_id, org_id, epoch)
    SELECT project.id, project.org_id, CASE WHEN state.deleted THEN 1 ELSE 0 END
    FROM public.projects AS project
    LEFT JOIN public.loader_raw_project_states AS state ON state.project_id = project.id;
ALTER TABLE public.projects FORCE ROW LEVEL SECURITY;

INSERT INTO public.deletion_requests (project_id, request_id, epoch, selector)
    SELECT project_id, '00000000-0000-0000-0000-000000000000'::uuid, 1, '{"kind":"project"}'::jsonb
    FROM public.deletion_project_epochs WHERE epoch = 1;

CREATE FUNCTION public.deletion_initialize_project() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
BEGIN
    -- A restored project can already have live deletion authority.
    INSERT INTO public.deletion_project_epochs (project_id, org_id) VALUES (NEW.id, NEW.org_id)
        ON CONFLICT (project_id) DO NOTHING;
    IF NOT EXISTS (
        SELECT FROM public.deletion_project_epochs WHERE project_id = NEW.id AND org_id = NEW.org_id
    ) THEN
        RAISE EXCEPTION 'restored project disagrees with deletion journal ownership' USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER deletion_initialize_project
    AFTER INSERT ON public.projects FOR EACH ROW EXECUTE FUNCTION public.deletion_initialize_project();

-- The worker admits deletions after checking the user's project authority.
-- A value_digest is a tenant-keyed digest of a stable normalized match value.
-- Actor and field requests remain pending until ingest and replay can enforce them.
CREATE FUNCTION public.deletion_append_request(
    p_project bigint,
    p_request uuid,
    p_selector jsonb,
    p_records public.event_rec_seq[] DEFAULT ARRAY[]::public.event_rec_seq[]
) RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    current_epoch bigint;
    previous_epoch bigint;
    previous_selector jsonb;
    canonical_records public.event_rec_seq[];
    previous_records public.event_rec_seq[];
    request_kind text := p_selector ->> 'kind';
BEGIN
    IF p_project IS NULL OR p_project IS DISTINCT FROM public.event_visibility_project() THEN
        RAISE EXCEPTION 'deletion requires matching project and organization scopes' USING ERRCODE = '42501';
    END IF;
    IF p_request IS NULL OR p_request = '00000000-0000-0000-0000-000000000000'::uuid
        OR p_records IS NULL OR EXISTS (SELECT FROM unnest(p_records) AS member(seq) WHERE seq IS NULL)
        OR NOT coalesce(CASE request_kind
            WHEN 'project' THEN p_selector = '{"kind":"project"}'::jsonb AND cardinality(p_records) = 0
            WHEN 'record_ids' THEN p_selector = '{"kind":"record_ids"}'::jsonb AND cardinality(p_records) > 0
            WHEN 'actor' THEN jsonb_typeof(p_selector -> 'value_digest') = 'string'
                AND (p_selector ->> 'value_digest') COLLATE "C" ~ '^[0-9a-f]{64}$'
                AND p_selector - 'value_digest' = '{"kind":"actor"}'::jsonb
                AND cardinality(p_records) = 0
            WHEN 'field' THEN jsonb_typeof(p_selector -> 'value_digest') = 'string'
                AND (p_selector ->> 'value_digest') COLLATE "C" ~ '^[0-9a-f]{64}$'
                AND jsonb_typeof(p_selector -> 'field_id') = 'string'
                AND (p_selector ->> 'field_id') COLLATE "C" ~ '^fld_[A-Za-z0-9]{1,124}$'
                AND p_selector - 'value_digest' - 'field_id' = '{"kind":"field"}'::jsonb
                AND cardinality(p_records) = 0
            ELSE false
        END, false)
    THEN
        RAISE EXCEPTION 'invalid deletion request' USING ERRCODE = '22023';
    END IF;

    SELECT authority.epoch INTO current_epoch
    FROM public.deletion_project_epochs AS authority
    WHERE authority.project_id = p_project
      AND authority.org_id = nullif(current_setting('bind.org_id', true), '')::uuid
    FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'deletion authority is unavailable' USING ERRCODE = '55000';
    END IF;

    canonical_records := ARRAY(SELECT DISTINCT seq FROM unnest(p_records) AS member(seq) ORDER BY seq);
    SELECT entry.epoch, entry.selector INTO previous_epoch, previous_selector
    FROM public.deletion_requests AS entry WHERE entry.project_id = p_project AND entry.request_id = p_request;
    IF FOUND THEN
        previous_records := ARRAY(
            SELECT rec_seq FROM public.deletion_request_records
            WHERE project_id = p_project AND request_id = p_request ORDER BY rec_seq
        );
        IF p_selector IS DISTINCT FROM previous_selector OR canonical_records IS DISTINCT FROM previous_records THEN
            RAISE EXCEPTION 'deletion request ID already belongs to different criteria' USING ERRCODE = '22023';
        END IF;
        RETURN previous_epoch;
    END IF;

    current_epoch := current_epoch + 1;
    INSERT INTO public.deletion_requests (project_id, request_id, epoch, selector)
        VALUES (p_project, p_request, current_epoch, p_selector);
    INSERT INTO public.deletion_request_records (project_id, request_id, rec_seq)
        SELECT p_project, p_request, seq FROM unnest(canonical_records) AS member(seq);
    IF request_kind = 'project' THEN
        INSERT INTO public.loader_raw_project_states (project_id, deleted) VALUES (p_project, true)
            ON CONFLICT (project_id) DO UPDATE SET deleted = true;
    END IF;
    UPDATE public.deletion_project_epochs SET epoch = current_epoch WHERE project_id = p_project;
    RETURN current_epoch;
END;
$$;

-- One statement sees both the epoch and the exact exclusions from one snapshot.
-- Return no row for a missing authority or mismatched scope.
CREATE FUNCTION public.deletion_read_snapshot(p_project bigint)
RETURNS TABLE (epoch bigint, decision text, rec_seqs jsonb)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
AS $$
    SELECT authority.epoch, result.decision,
           CASE WHEN result.decision = 'exclude_records' THEN (
               SELECT coalesce(jsonb_agg(records.seq::text ORDER BY records.seq), '[]'::jsonb)
               FROM (
                   SELECT DISTINCT rec_seq AS seq FROM public.deletion_request_records
                   WHERE project_id = authority.project_id ORDER BY seq LIMIT 1025
               ) AS records
           ) ELSE '[]'::jsonb END
    FROM public.deletion_project_epochs AS authority
    CROSS JOIN LATERAL (
        SELECT CASE
            WHEN EXISTS (
                SELECT FROM public.deletion_requests
                WHERE project_id = authority.project_id AND kind = 'project'
            ) THEN 'project_deleted'
            WHEN EXISTS (
                SELECT FROM public.deletion_requests
                WHERE project_id = authority.project_id AND kind IN ('actor', 'field')
            ) OR EXISTS (
                SELECT FROM public.loader_raw_project_states WHERE project_id = authority.project_id AND deleted
            ) THEN 'pending'
            ELSE 'exclude_records'
        END AS decision
    ) AS result
    WHERE authority.project_id = p_project
      AND authority.project_id = (SELECT public.event_visibility_project())
      AND authority.org_id = nullif(current_setting('bind.org_id', true), '')::uuid
$$;

REVOKE ALL ON public.deletion_project_epochs, public.deletion_requests, public.deletion_request_records FROM PUBLIC;
REVOKE ALL ON FUNCTION public.deletion_initialize_project(),
    public.deletion_append_request(bigint, uuid, jsonb, public.event_rec_seq[]),
    public.deletion_read_snapshot(bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.deletion_append_request(bigint, uuid, jsonb, public.event_rec_seq[]) TO bind_worker;
GRANT EXECUTE ON FUNCTION public.deletion_read_snapshot(bigint) TO bind_api, bind_worker, bind_loader;
