CREATE TABLE public.dashboard_suggestions (
    project_id bigint NOT NULL,
    id uuid NOT NULL DEFAULT gen_random_uuid(),
    run_id uuid NOT NULL,
    ordinal integer NOT NULL CHECK (ordinal BETWEEN 1 AND 10),
    patch jsonb NOT NULL,
    candidate_keys text[] NOT NULL,
    reason text NOT NULL,
    score numeric NOT NULL CHECK (score BETWEEN 0.35 AND 1),
    created_at timestamptz NOT NULL,
    expires_at timestamptz NOT NULL,
    status text NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'accepted', 'dismissed')),
    decided_by uuid,
    decided_at timestamptz,
    accepted_revision bigint,
    PRIMARY KEY (project_id, id),
    UNIQUE (project_id, run_id, ordinal),
    FOREIGN KEY (project_id, run_id) REFERENCES public.dashboard_runs ON DELETE CASCADE,
    FOREIGN KEY (project_id, accepted_revision) REFERENCES public.dashboard_revisions ON DELETE CASCADE,
    CHECK ((status = 'open') = (decided_at IS NULL)),
    CHECK ((decided_at IS NULL) = (decided_by IS NULL)),
    CHECK ((status = 'accepted') = (accepted_revision IS NOT NULL))
);

CREATE INDEX dashboard_suggestions_open ON public.dashboard_suggestions (project_id, expires_at)
    WHERE status = 'open';

CREATE TABLE public.dashboard_suppressions (
    project_id bigint NOT NULL REFERENCES public.projects ON DELETE CASCADE,
    candidate_key text NOT NULL CHECK (candidate_key COLLATE "C" ~ '^[0-9a-f]{64}$'),
    expires_at timestamptz NOT NULL,
    PRIMARY KEY (project_id, candidate_key)
);

ALTER TABLE public.dashboard_suggestions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.dashboard_suggestions FORCE ROW LEVEL SECURITY;
CREATE POLICY dashboard_suggestions_scope ON public.dashboard_suggestions
    USING (project_id = (SELECT public.event_visibility_project()));
ALTER TABLE public.dashboard_suppressions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.dashboard_suppressions FORCE ROW LEVEL SECURITY;
CREATE POLICY dashboard_suppressions_scope ON public.dashboard_suppressions
    USING (project_id = (SELECT public.event_visibility_project()));
REVOKE ALL ON public.dashboard_suggestions, public.dashboard_suppressions FROM PUBLIC, bind_api, bind_worker;

-- An offer belongs to the same transaction as the run's publish checkpoint.
CREATE FUNCTION public.dashboard_check_offer_finished() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
    IF NOT EXISTS (SELECT FROM public.dashboard_runs
        WHERE (project_id, id) = (NEW.project_id, NEW.run_id) AND status = 'finished') THEN
        RAISE EXCEPTION 'dashboard suggestion requires a finished run' USING ERRCODE = '55000';
    END IF;
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER dashboard_check_offer_finished AFTER INSERT ON public.dashboard_suggestions
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION public.dashboard_check_offer_finished();

-- Stage before the optional revision write, in priority order. The effective
-- expected head is read from the committed run receipt once it is visible.
CREATE FUNCTION public.dashboard_stage_suggestions(p_project bigint, p_run uuid, p_lease uuid, p_offers jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
    disposition jsonb;
    offer jsonb;
    keys text[];
    checked_at timestamptz;
    run_epoch bigint;
    remaining integer;
    inserted integer := 0;
BEGIN
    disposition := public.dashboard_run_step(p_project, p_run, 'publication', p_lease, NULL, NULL, NULL);
    IF disposition ->> 'status' NOT IN ('apply', 'suggest') THEN
        RETURN disposition;
    END IF;
    IF jsonb_typeof(p_offers) IS DISTINCT FROM 'array' OR octet_length(p_offers::text) > 262144 THEN
        RAISE EXCEPTION 'invalid dashboard suggestion batch' USING ERRCODE = '22023';
    END IF;
    IF jsonb_array_length(p_offers) > 10 THEN
        RAISE EXCEPTION 'too many dashboard suggestions in a batch' USING ERRCODE = '22023';
    END IF;
    IF EXISTS (SELECT FROM public.dashboard_suggestions WHERE (project_id, run_id) = (p_project, p_run)) THEN
        RAISE EXCEPTION 'dashboard suggestions already staged for this run' USING ERRCODE = '55000';
    END IF;

    SELECT deletion_epoch INTO STRICT run_epoch FROM public.dashboard_runs
        WHERE (project_id, id) = (p_project, p_run);
    checked_at := clock_timestamp();
    SELECT 10 - count(*) INTO remaining FROM public.dashboard_suggestions AS suggestion
    JOIN public.dashboard_runs AS run ON (run.project_id, run.id) = (suggestion.project_id, suggestion.run_id)
    WHERE suggestion.project_id = p_project AND run.deletion_epoch = run_epoch
      AND suggestion.status = 'open' AND suggestion.expires_at > checked_at;

    FOR offer IN SELECT value FROM jsonb_array_elements(p_offers) LOOP
        IF jsonb_typeof(offer) IS DISTINCT FROM 'object' THEN
            RAISE EXCEPTION 'invalid dashboard suggestion' USING ERRCODE = '22023';
        END IF;
        IF offer - ARRAY['patch', 'candidate_keys', 'reason', 'score'] <> '{}'::jsonb
            OR jsonb_typeof(offer -> 'patch') IS DISTINCT FROM 'object'
            OR jsonb_typeof(offer #> '{patch,ops}') IS DISTINCT FROM 'array'
            OR jsonb_typeof(offer -> 'candidate_keys') IS DISTINCT FROM 'array'
            OR jsonb_typeof(offer -> 'score') IS DISTINCT FROM 'number'
            OR jsonb_typeof(offer -> 'reason') IS DISTINCT FROM 'string'
            OR char_length(btrim(offer ->> 'reason')) NOT BETWEEN 1 AND 500
            OR (offer ->> 'score')::numeric NOT BETWEEN 0.35 AND 1 THEN
            RAISE EXCEPTION 'invalid dashboard suggestion' USING ERRCODE = '22023';
        END IF;
        IF jsonb_array_length(offer #> '{patch,ops}') NOT BETWEEN 1 AND 128
            OR jsonb_array_length(offer -> 'candidate_keys') > 40 THEN
            RAISE EXCEPTION 'invalid dashboard suggestion size' USING ERRCODE = '22023';
        END IF;
        IF EXISTS (SELECT FROM jsonb_array_elements(offer -> 'candidate_keys') AS candidate(key)
            WHERE jsonb_typeof(key) IS DISTINCT FROM 'string') THEN
            RAISE EXCEPTION 'invalid dashboard candidate key' USING ERRCODE = '22023';
        END IF;
        SELECT coalesce(array_agg(DISTINCT key ORDER BY key), '{}') INTO keys
            FROM jsonb_array_elements_text(offer -> 'candidate_keys') AS candidate(key);
        IF EXISTS (SELECT FROM unnest(keys) AS candidate(key)
            WHERE key IS NULL OR key COLLATE "C" !~ '^[0-9a-f]{64}$') THEN
            RAISE EXCEPTION 'invalid dashboard candidate key' USING ERRCODE = '22023';
        END IF;
        IF inserted < remaining AND NOT EXISTS (SELECT FROM public.dashboard_suppressions
            WHERE project_id = p_project AND candidate_key = ANY(keys) AND expires_at > checked_at) THEN
            inserted := inserted + 1;
            INSERT INTO public.dashboard_suggestions (
                project_id, run_id, ordinal, patch, candidate_keys, reason, score, created_at, expires_at
            ) VALUES (p_project, p_run, inserted, offer -> 'patch', keys, offer ->> 'reason',
                (offer ->> 'score')::numeric, checked_at, checked_at + interval '720 hours');
        END IF;
    END LOOP;
    RETURN jsonb_build_object('status', 'staged', 'count', inserted);
END;
$$;

CREATE FUNCTION public.dashboard_read_suggestions(p_project bigint, p_user uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
    journal record;
BEGIN
    IF NOT public.dashboard_user_can_edit(p_project, p_user) THEN
        RETURN NULL;
    END IF;
    SELECT * INTO journal FROM public.field_stats_lock_deletion_snapshot(p_project);
    IF NOT FOUND OR journal.decision <> 'exclude_records' THEN
        RETURN NULL;
    END IF;
    RETURN (SELECT coalesce(jsonb_agg(jsonb_build_object(
        'id', suggestion.id, 'run', 'run_' || run.id::text, 'patch', suggestion.patch,
        'reason', suggestion.reason, 'score', suggestion.score, 'expires_at', suggestion.expires_at,
        'expected_revision', coalesce(run.stages -> 8 ->> 'revision', run.base_revision::text)
    ) ORDER BY suggestion.created_at DESC, suggestion.ordinal), '[]'::jsonb)
    FROM public.dashboard_suggestions AS suggestion
    JOIN public.dashboard_runs AS run ON (run.project_id, run.id) = (suggestion.project_id, suggestion.run_id)
    WHERE suggestion.project_id = p_project AND suggestion.status = 'open' AND run.status = 'finished'
        AND suggestion.expires_at > statement_timestamp() AND run.deletion_epoch = journal.epoch);
END;
$$;

CREATE FUNCTION public.dashboard_dismiss_suggestion(p_project bigint, p_user uuid, p_suggestion uuid)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
    journal record;
    suggestion public.dashboard_suggestions%ROWTYPE;
    checked_at timestamptz;
BEGIN
    IF NOT public.dashboard_run_lock_project(p_project) OR NOT public.dashboard_user_can_edit(p_project, p_user) THEN
        RETURN 'not_found';
    END IF;
    SELECT * INTO journal FROM public.field_stats_lock_deletion_snapshot(p_project);
    IF NOT FOUND OR journal.decision <> 'exclude_records' THEN
        RETURN 'not_found';
    END IF;
    SELECT stored.* INTO suggestion FROM public.dashboard_suggestions AS stored
    JOIN public.dashboard_runs AS run ON (run.project_id, run.id) = (stored.project_id, stored.run_id)
    WHERE (stored.project_id, stored.id) = (p_project, p_suggestion)
      AND run.status = 'finished' AND run.deletion_epoch = journal.epoch FOR UPDATE OF stored;
    IF NOT FOUND THEN
        RETURN 'not_found';
    END IF;
    IF suggestion.status = 'dismissed' THEN
        RETURN 'dismissed';
    END IF;
    checked_at := clock_timestamp();
    IF suggestion.status <> 'open' OR suggestion.expires_at <= checked_at THEN
        RETURN 'not_open';
    END IF;
    INSERT INTO public.dashboard_suppressions AS suppression (project_id, candidate_key, expires_at)
        SELECT p_project, key, checked_at + interval '2160 hours' FROM unnest(suggestion.candidate_keys) AS candidate(key)
    ON CONFLICT (project_id, candidate_key) DO UPDATE
        SET expires_at = greatest(suppression.expires_at, EXCLUDED.expires_at);
    UPDATE public.dashboard_suggestions SET status = 'dismissed', decided_by = p_user, decided_at = checked_at
        WHERE (project_id, id) = (p_project, p_suggestion);
    RETURN 'dismissed';
END;
$$;

-- The API validates the stored patch against the current basis before passing
-- the resulting snapshot. This transaction is the authority for accepting it.
CREATE FUNCTION public.dashboard_accept_suggestion(p_project bigint, p_user uuid, p_suggestion uuid,
    p_expected bigint, p_registry bigint, p_deletion bigint, p_snapshot jsonb, p_changes jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
    journal record;
    suggestion public.dashboard_suggestions%ROWTYPE;
    expected_head bigint;
    revision bigint;
BEGIN
    IF NOT public.dashboard_run_lock_project(p_project) OR NOT public.dashboard_user_can_edit(p_project, p_user) THEN
        RETURN '{"status":"not_found"}';
    END IF;
    SELECT * INTO journal FROM public.field_stats_lock_deletion_snapshot(p_project);
    IF NOT FOUND OR journal.decision <> 'exclude_records' THEN
        RETURN '{"status":"not_found"}';
    END IF;
    SELECT stored.* INTO suggestion FROM public.dashboard_suggestions AS stored
    JOIN public.dashboard_runs AS run ON (run.project_id, run.id) = (stored.project_id, stored.run_id)
    WHERE (stored.project_id, stored.id) = (p_project, p_suggestion)
      AND run.status = 'finished' AND run.deletion_epoch = journal.epoch FOR UPDATE OF stored;
    IF NOT FOUND THEN
        RETURN '{"status":"not_found"}';
    END IF;
    IF suggestion.status = 'accepted' AND suggestion.decided_by = p_user THEN
        RETURN jsonb_build_object('status', 'accepted', 'revision', suggestion.accepted_revision::text);
    END IF;
    IF suggestion.status <> 'open' OR suggestion.expires_at <= clock_timestamp() THEN
        RETURN '{"status":"not_open"}';
    END IF;
    SELECT coalesce((run.stages -> 8 ->> 'revision')::bigint, run.base_revision) INTO STRICT expected_head
        FROM public.dashboard_runs AS run WHERE (run.project_id, run.id) = (p_project, suggestion.run_id);
    IF p_expected IS DISTINCT FROM expected_head
        OR public.dashboard_run_head(p_project) IS DISTINCT FROM expected_head THEN
        RETURN '{"status":"stale_revision"}';
    END IF;
    IF NOT public.dashboard_lock_save_basis(p_project, p_registry, p_deletion) THEN
        RETURN '{"status":"stale_basis"}';
    END IF;
    IF jsonb_typeof(p_snapshot) IS DISTINCT FROM 'object' OR octet_length(p_snapshot::text) > 1048576
        OR jsonb_typeof(p_changes) IS DISTINCT FROM 'array' OR octet_length(p_changes::text) > 65536 THEN
        RETURN '{"status":"invalid_publication"}';
    END IF;
    IF jsonb_array_length(p_changes) NOT BETWEEN 1 AND 128 THEN
        RETURN '{"status":"invalid_publication"}';
    END IF;
    revision := public.dashboard_publish_revision(p_project, expected_head, p_snapshot, 'user', p_user::text,
        'suggestion_accepted', 'Accepted dashboard suggestion.', p_changes);
    UPDATE public.dashboard_suggestions SET status = 'accepted', decided_by = p_user,
        decided_at = clock_timestamp(), accepted_revision = revision WHERE (project_id, id) = (p_project, p_suggestion);
    RETURN jsonb_build_object('status', 'accepted', 'revision', revision::text);
END;
$$;

CREATE FUNCTION public.dashboard_read_suppressions(p_project bigint)
RETURNS TABLE(candidate_key text, expires_at_unix bigint)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
    SELECT suppression.candidate_key, floor(extract(epoch FROM suppression.expires_at))::bigint
    FROM public.dashboard_suppressions AS suppression
    WHERE suppression.project_id = p_project AND p_project = public.event_visibility_project()
      AND suppression.expires_at > statement_timestamp()
      AND EXISTS (SELECT FROM public.deletion_read_snapshot(p_project) WHERE decision = 'exclude_records')
    ORDER BY suppression.candidate_key
$$;

REVOKE ALL ON FUNCTION public.dashboard_check_offer_finished(),
    public.dashboard_stage_suggestions(bigint, uuid, uuid, jsonb),
    public.dashboard_read_suggestions(bigint, uuid), public.dashboard_dismiss_suggestion(bigint, uuid, uuid),
    public.dashboard_accept_suggestion(bigint, uuid, uuid, bigint, bigint, bigint, jsonb, jsonb),
    public.dashboard_read_suppressions(bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.dashboard_stage_suggestions(bigint, uuid, uuid, jsonb),
    public.dashboard_read_suppressions(bigint) TO bind_worker;
GRANT EXECUTE ON FUNCTION public.dashboard_read_suggestions(bigint, uuid),
    public.dashboard_dismiss_suggestion(bigint, uuid, uuid),
    public.dashboard_accept_suggestion(bigint, uuid, uuid, bigint, bigint, bigint, jsonb, jsonb) TO bind_api;
