CREATE TYPE public.dashboard_run_trigger AS ENUM (
    'first_structured_events', 'schema_change', 'registry_break', 'weekly_review', 'user_request'
);
CREATE TYPE public.dashboard_autoplay AS ENUM ('automatic', 'suggest_only', 'off');

CREATE TABLE public.dashboard_run_settings (
    project_id bigint PRIMARY KEY REFERENCES public.projects ON DELETE CASCADE,
    autoplay public.dashboard_autoplay NOT NULL,
    epoch bigint NOT NULL CHECK (epoch > 0)
);

CREATE TABLE public.dashboard_runs (
    project_id bigint NOT NULL REFERENCES public.projects ON DELETE CASCADE,
    id uuid NOT NULL,
    trigger public.dashboard_run_trigger NOT NULL,
    signal jsonb NOT NULL,
    signal_position bigint,
    requested_by uuid,
    admitted_at timestamptz NOT NULL,
    cutoff_ns bigint NOT NULL CHECK (cutoff_ns > 0),
    base_revision bigint,
    deletion_epoch bigint NOT NULL,
    autoplay public.dashboard_autoplay NOT NULL,
    policy_epoch bigint NOT NULL,
    status text NOT NULL DEFAULT 'active' CHECK (status IN
        ('active', 'finished', 'abandoned', 'expired', 'stale_revision', 'deletion_changed', 'policy_off')),
    lease_token uuid,
    lease_until timestamptz,
    stages jsonb NOT NULL DEFAULT '[]' CHECK (jsonb_array_length(stages) BETWEEN 0 AND 9),
    PRIMARY KEY (project_id, id),
    CHECK ((lease_token IS NULL) = (lease_until IS NULL)),
    CHECK (status = 'active' OR lease_token IS NULL),
    CHECK ((status = 'finished') = (jsonb_array_length(stages) = 9)),
    CHECK ((trigger = 'user_request') = (requested_by IS NOT NULL))
);

CREATE UNIQUE INDEX dashboard_runs_one_active ON public.dashboard_runs (project_id) WHERE status = 'active';
CREATE UNIQUE INDEX dashboard_runs_first ON public.dashboard_runs (project_id)
    WHERE trigger = 'first_structured_events';
CREATE INDEX dashboard_runs_quota ON public.dashboard_runs (project_id, admitted_at DESC);
CREATE INDEX dashboard_runs_signal ON public.dashboard_runs (project_id, trigger, signal_position DESC)
    WHERE signal_position IS NOT NULL;

-- Reserve the canonical run actor ID on the existing revision/changelog authority.
CREATE UNIQUE INDEX dashboard_changelog_run_actor ON public.dashboard_changelog (project_id, actor_id)
    WHERE actor_kind = 'agent'
      AND actor_id COLLATE "C" ~ '^run_[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$';

ALTER TABLE public.dashboard_run_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.dashboard_run_settings FORCE ROW LEVEL SECURITY;
CREATE POLICY dashboard_run_settings_scope ON public.dashboard_run_settings
    USING (project_id = (SELECT public.event_visibility_project()));
ALTER TABLE public.dashboard_runs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.dashboard_runs FORCE ROW LEVEL SECURITY;
CREATE POLICY dashboard_runs_scope ON public.dashboard_runs
    USING (project_id = (SELECT public.event_visibility_project()));
REVOKE ALL ON public.dashboard_runs, public.dashboard_run_settings FROM PUBLIC, bind_api, bind_worker;

CREATE FUNCTION public.dashboard_run_serialize(p_project bigint) RETURNS void
LANGUAGE sql SET search_path = pg_catalog AS $$
    SELECT pg_advisory_xact_lock(20261127, (p_project - 2147483648)::integer)
    WHERE p_project BETWEEN 1 AND 4294967295
$$;

-- Keep the project alive while serializing its run and policy changes.
CREATE FUNCTION public.dashboard_run_lock_project(p_project bigint) RETURNS boolean
LANGUAGE plpgsql SET search_path = pg_catalog AS $$
BEGIN
    IF current_setting('transaction_isolation') <> 'read committed' THEN
        RAISE EXCEPTION 'dashboard runs require READ COMMITTED' USING ERRCODE = '25000';
    END IF;
    PERFORM FROM public.projects
        WHERE id = p_project AND id = public.event_visibility_project() FOR KEY SHARE;
    IF NOT FOUND THEN
        RETURN false;
    END IF;
    PERFORM public.dashboard_run_serialize(p_project);
    RETURN true;
END;
$$;

-- Make the absent-head case follow the same project-before-dashboard lock order.
CREATE FUNCTION public.dashboard_run_lock_dashboard_insert() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
    PERFORM public.dashboard_run_serialize(NEW.project_id);
    RETURN NEW;
END;
$$;
CREATE TRIGGER dashboard_run_lock_dashboard_insert BEFORE INSERT ON public.dashboards
    FOR EACH ROW EXECUTE FUNCTION public.dashboard_run_lock_dashboard_insert();

CREATE FUNCTION public.dashboard_set_autoplay(p_project bigint, p_user uuid, p_mode public.dashboard_autoplay)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
    IF p_mode IS NULL OR NOT public.dashboard_run_lock_project(p_project) THEN
        RETURN false;
    END IF;
    PERFORM FROM public.memberships
        WHERE org_id = nullif(current_setting('bind.org_id', true), '')::uuid
          AND user_id = p_user AND role IN ('owner', 'admin') FOR SHARE;
    IF NOT FOUND OR NOT EXISTS (
        SELECT FROM public.field_stats_lock_deletion_snapshot(p_project) WHERE decision = 'exclude_records'
    ) THEN
        RETURN false;
    END IF;
    IF p_mode = 'automatic' AND NOT EXISTS (
        SELECT FROM public.dashboard_run_settings WHERE project_id = p_project
    ) THEN
        RETURN true;
    END IF;
    INSERT INTO public.dashboard_run_settings AS settings (project_id, autoplay, epoch)
        VALUES (p_project, p_mode, 1)
        ON CONFLICT (project_id) DO UPDATE SET autoplay = EXCLUDED.autoplay, epoch = settings.epoch + 1
        WHERE settings.autoplay <> EXCLUDED.autoplay;
    RETURN true;
END;
$$;

CREATE FUNCTION public.dashboard_run_head(p_project bigint) RETURNS bigint
LANGUAGE sql SET search_path = pg_catalog AS $$
    SELECT head_revision FROM public.dashboards WHERE project_id = p_project FOR NO KEY UPDATE
$$;

CREATE FUNCTION public.dashboard_run_admit(
    p_project bigint, p_id uuid, p_trigger public.dashboard_run_trigger, p_user uuid, p_signal jsonb
) RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog SET timezone = 'UTC' AS $$
DECLARE
    prior public.dashboard_runs%ROWTYPE;
    current_autoplay public.dashboard_autoplay;
    current_policy_epoch bigint;
    current_head bigint;
    journal record;
    admitted timestamptz;
    now_ns bigint;
    first_ns bigint;
    position_ns bigint;
    previous_ns bigint;
    stagger interval;
    cadence interval;
    due timestamptz;
    items jsonb;
BEGIN
    IF NOT public.dashboard_run_lock_project(p_project) THEN
        RETURN 'scope_denied';
    END IF;
    IF p_id IS NULL OR p_id = '00000000-0000-0000-0000-000000000000'::uuid OR p_trigger IS NULL
        OR jsonb_typeof(p_signal) IS DISTINCT FROM 'object' OR octet_length(p_signal::text) > 16384
        OR ((p_trigger = 'user_request') <> (p_user IS NOT NULL))
    THEN
        RETURN 'invalid_signal';
    END IF;
    IF p_trigger = 'user_request' AND NOT public.dashboard_user_can_edit(p_project, p_user) THEN
        RETURN 'actor_denied';
    END IF;
    SELECT * INTO journal FROM public.field_stats_lock_deletion_snapshot(p_project);
    IF NOT FOUND OR journal.decision <> 'exclude_records' OR jsonb_array_length(journal.rec_seqs) > 1024 THEN
        RETURN 'deletion_changed';
    END IF;
    SELECT * INTO prior FROM public.dashboard_runs WHERE (project_id, id) = (p_project, p_id);
    IF FOUND THEN
        IF (prior.trigger, prior.requested_by, prior.signal) IS DISTINCT FROM (p_trigger, p_user, p_signal) THEN
            RETURN 'request_conflict';
        END IF;
        RETURN 'replay';
    END IF;

    SELECT autoplay, epoch INTO current_autoplay, current_policy_epoch
        FROM public.dashboard_run_settings WHERE project_id = p_project;
    current_autoplay := coalesce(current_autoplay, 'automatic');
    IF current_autoplay = 'off' AND p_trigger <> 'user_request' THEN
        RETURN 'policy_off';
    END IF;
    current_head := public.dashboard_run_head(p_project);
    admitted := clock_timestamp();
    now_ns := (extract(epoch FROM admitted) * 1000000000)::bigint;

    -- The worker supplies scoped observations. The database owns time, deduplication and limits.
    BEGIN
        CASE p_trigger
        WHEN 'first_structured_events' THEN
            first_ns := (p_signal ->> 'first_event_ns')::bigint;
            IF p_signal - ARRAY['first_event_ns', 'published_event_types', 'total_events'] <> '{}'::jsonb
                OR first_ns IS NULL OR first_ns NOT BETWEEN 1 AND now_ns
                OR NOT coalesce((p_signal ->> 'published_event_types')::bigint >= 0, false)
                OR NOT coalesce((p_signal ->> 'total_events')::bigint > 0, false) THEN
                RETURN 'invalid_signal';
            END IF;
            IF EXISTS (SELECT FROM public.dashboard_runs WHERE project_id = p_project AND trigger = p_trigger) THEN
                RETURN 'already_triggered';
            END IF;
            IF now_ns - first_ns < 600000000000 AND
                ((p_signal ->> 'published_event_types')::bigint < 3 OR (p_signal ->> 'total_events')::bigint < 200)
            THEN
                RETURN 'not_due';
            END IF;
        WHEN 'schema_change' THEN
            first_ns := (p_signal ->> 'first_change_ns')::bigint;
            position_ns := (p_signal ->> 'last_change_ns')::bigint;
            IF p_signal - ARRAY['first_change_ns', 'last_change_ns', 'event_count', 'change'] <> '{}'::jsonb
                OR first_ns IS NULL OR position_ns IS NULL OR first_ns < 1
                OR position_ns NOT BETWEEN first_ns AND now_ns
                OR NOT coalesce((p_signal ->> 'event_count')::bigint >= 0, false)
                OR p_signal ->> 'change' IS NULL OR p_signal ->> 'change' NOT IN ('first_active_parser', 'known_semantic')
            THEN
                RETURN 'invalid_signal';
            END IF;
            IF (p_signal ->> 'event_count')::bigint < 100
                OR (now_ns - position_ns < 1800000000000 AND now_ns - first_ns < 21600000000000) THEN
                RETURN 'not_due';
            END IF;
        WHEN 'registry_break' THEN
            position_ns := (p_signal ->> 'last_break_ns')::bigint;
            items := p_signal -> 'broken_items';
            IF p_signal - ARRAY['last_break_ns', 'broken_items'] <> '{}'::jsonb
                OR position_ns IS NULL OR position_ns NOT BETWEEN 1 AND now_ns
                OR jsonb_typeof(items) IS DISTINCT FROM 'array'
            THEN
                RETURN 'invalid_signal';
            END IF;
            IF jsonb_array_length(items) NOT BETWEEN 1 AND 96
                OR EXISTS (SELECT FROM jsonb_array_elements(items) AS item(value)
                           WHERE jsonb_typeof(value) <> 'string'
                              OR octet_length(value #>> '{}') NOT BETWEEN 1 AND 128)
                OR (SELECT count(DISTINCT value) FROM jsonb_array_elements(items) AS item(value))
                    <> jsonb_array_length(items)
            THEN
                RETURN 'invalid_signal';
            END IF;
            IF now_ns - position_ns < 300000000000 OR current_head IS NULL OR EXISTS (
                SELECT FROM jsonb_array_elements_text(items) AS broken(id)
                WHERE NOT EXISTS (
                    SELECT FROM public.dashboard_revisions AS revision,
                        LATERAL jsonb_array_elements(revision.snapshot -> 'items') AS item(value)
                    WHERE (revision.project_id, revision.revision) = (p_project, current_head)
                      AND item.value ->> 'id' = broken.id
                )
            ) THEN
                RETURN 'not_due';
            END IF;
        WHEN 'weekly_review' THEN
            first_ns := (p_signal ->> 'last_view_ns')::bigint;
            IF p_signal - 'last_view_ns' <> '{}'::jsonb
                OR (first_ns IS NOT NULL AND first_ns NOT BETWEEN 1 AND now_ns) THEN
                RETURN 'invalid_signal';
            END IF;
            stagger := make_interval(mins => mod(p_project * 48271, 10080)::integer);
            IF first_ns IS NULL OR now_ns - first_ns >= 1209600000000000 THEN
                cadence := interval '1 month';
                due := date_trunc('month', admitted) + stagger;
                IF due > admitted THEN
                    due := date_trunc('month', admitted) - cadence + stagger;
                END IF;
            ELSE
                cadence := interval '7 days';
                due := date_bin(cadence, admitted - stagger, timestamptz '1970-01-05 00:00:00+00') + stagger;
            END IF;
            position_ns := (extract(epoch FROM due) * 1000000000)::bigint;
        WHEN 'user_request' THEN
            IF p_signal <> '{}'::jsonb THEN
                RETURN 'invalid_signal';
            END IF;
        END CASE;
    EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range OR invalid_parameter_value THEN
        RETURN 'invalid_signal';
    END;

    IF position_ns IS NOT NULL THEN
        SELECT signal_position INTO previous_ns FROM public.dashboard_runs
            WHERE project_id = p_project AND trigger = p_trigger AND signal_position IS NOT NULL
            ORDER BY signal_position DESC LIMIT 1;
        IF position_ns <= previous_ns OR (p_trigger = 'schema_change' AND first_ns <= previous_ns) THEN
            RETURN 'already_triggered';
        END IF;
        IF p_trigger = 'weekly_review' AND previous_ns >
            (extract(epoch FROM due - cadence) * 1000000000)::bigint THEN
            RETURN 'not_due';
        END IF;
    END IF;

    UPDATE public.dashboard_runs
    SET status = CASE WHEN deletion_epoch <> journal.epoch THEN 'deletion_changed'
                      WHEN base_revision IS DISTINCT FROM current_head THEN 'stale_revision'
                      WHEN current_autoplay = 'off' AND trigger <> 'user_request' THEN 'policy_off'
                      ELSE 'expired' END,
        lease_token = NULL, lease_until = NULL
    WHERE project_id = p_project AND status = 'active' AND
        (admitted_at <= admitted - interval '24 hours' OR deletion_epoch <> journal.epoch
         OR base_revision IS DISTINCT FROM current_head OR (current_autoplay = 'off' AND trigger <> 'user_request'));
    IF EXISTS (SELECT FROM public.dashboard_runs WHERE project_id = p_project AND status = 'active') THEN
        RETURN 'busy';
    END IF;
    IF (SELECT count(*) FROM public.dashboard_runs
        WHERE project_id = p_project AND (trigger = 'user_request') = (p_trigger = 'user_request')
          AND admitted_at > admitted - CASE WHEN p_trigger = 'user_request' THEN interval '1 hour'
                                          ELSE interval '24 hours' END)
        >= (CASE WHEN p_trigger = 'user_request' THEN 6 ELSE 4 END)
    THEN
        RETURN 'quota';
    END IF;

    INSERT INTO public.dashboard_runs (
        project_id, id, trigger, signal, signal_position, requested_by, admitted_at, cutoff_ns,
        base_revision, deletion_epoch, autoplay, policy_epoch
    ) VALUES (
        p_project, p_id, p_trigger, p_signal, position_ns, p_user, admitted, now_ns, current_head,
        journal.epoch, current_autoplay, coalesce(current_policy_epoch, 0)
    );
    RETURN 'admitted';
END;
$$;

CREATE FUNCTION public.dashboard_run_step(
    p_project bigint, p_id uuid, p_operation text, p_lease uuid, p_stage integer,
    p_output jsonb, p_published_revision bigint
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
    run public.dashboard_runs%ROWTYPE;
    journal record;
    current_autoplay public.dashboard_autoplay;
    current_policy_epoch bigint;
    current_head bigint;
    published bigint;
    can_apply boolean;
    checked_at timestamptz;
    denial text;
    completed integer;
BEGIN
    IF NOT public.dashboard_run_lock_project(p_project) THEN
        RETURN '{"status":"scope_denied"}';
    END IF;
    SELECT * INTO run FROM public.dashboard_runs WHERE (project_id, id) = (p_project, p_id);
    IF NOT FOUND THEN
        RETURN '{"status":"not_found"}';
    END IF;
    SELECT * INTO journal FROM public.field_stats_lock_deletion_snapshot(p_project);
    IF NOT FOUND OR journal.decision <> 'exclude_records' OR jsonb_array_length(journal.rec_seqs) > 1024
        OR journal.epoch <> run.deletion_epoch THEN
        UPDATE public.dashboard_runs SET status = 'deletion_changed', lease_token = NULL, lease_until = NULL
            WHERE (project_id, id) = (p_project, p_id) AND status = 'active';
        RETURN '{"status":"deletion_changed"}';
    END IF;
    IF p_operation = 'read' THEN
        RETURN jsonb_build_object('status', run.status, 'stages', run.stages, 'trigger', run.trigger,
            'signal', run.signal, 'cutoff_ns', run.cutoff_ns::text, 'base_revision', run.base_revision::text,
            'deletion_epoch', run.deletion_epoch::text, 'autoplay', run.autoplay, 'policy_epoch', run.policy_epoch::text);
    END IF;
    IF run.status <> 'active' THEN
        RETURN jsonb_build_object('status', run.status);
    END IF;

    SELECT autoplay, epoch INTO current_autoplay, current_policy_epoch
        FROM public.dashboard_run_settings WHERE project_id = p_project;
    current_autoplay := coalesce(current_autoplay, 'automatic');
    can_apply := run.trigger <> 'user_request' AND run.autoplay = 'automatic' AND current_autoplay = 'automatic'
        AND run.policy_epoch = coalesce(current_policy_epoch, 0)
        AND (run.trigger <> 'first_structured_events' OR run.base_revision IS NULL);
    current_head := public.dashboard_run_head(p_project);
    checked_at := clock_timestamp();
    IF p_operation <> 'claim' AND (run.lease_token IS NULL OR run.lease_token IS DISTINCT FROM p_lease
                                   OR run.lease_until <= checked_at) THEN
        RETURN '{"status":"fenced"}';
    END IF;

    IF p_operation IN ('publication', 'finish') THEN
        SELECT revision INTO published FROM public.dashboard_changelog
            WHERE project_id = p_project AND actor_id = 'run_' || p_id::text AND actor_kind = 'agent'
              AND actor_id COLLATE "C" ~ '^run_[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$';
    END IF;
    IF run.admitted_at <= checked_at - interval '24 hours' THEN
        denial := 'expired';
    ELSIF current_autoplay = 'off' AND run.trigger <> 'user_request' THEN
        denial := 'policy_off';
    ELSIF current_head IS DISTINCT FROM run.base_revision OR published IS NOT NULL THEN
        IF NOT (p_operation = 'finish' AND can_apply AND p_published_revision IS NOT NULL
                AND p_published_revision = coalesce(run.base_revision, 0) + 1
                AND current_head IS NOT DISTINCT FROM p_published_revision
                AND published IS NOT DISTINCT FROM p_published_revision) THEN
            denial := 'stale_revision';
        END IF;
    END IF;
    IF denial IS NOT NULL THEN
        UPDATE public.dashboard_runs SET status = denial, lease_token = NULL, lease_until = NULL
            WHERE (project_id, id) = (p_project, p_id);
        RETURN jsonb_build_object('status', denial);
    END IF;

    completed := jsonb_array_length(run.stages);
    CASE p_operation
    WHEN 'claim' THEN
        IF run.lease_until > checked_at THEN
            RETURN '{"status":"busy"}';
        END IF;
        UPDATE public.dashboard_runs SET lease_token = gen_random_uuid(), lease_until = checked_at + interval '2 minutes'
            WHERE (project_id, id) = (p_project, p_id) RETURNING lease_token INTO run.lease_token;
        RETURN jsonb_build_object('status', 'claimed', 'run_id', run.id, 'lease', run.lease_token,
            'stages', run.stages, 'trigger', run.trigger, 'signal', run.signal, 'cutoff_ns', run.cutoff_ns::text,
            'base_revision', run.base_revision::text, 'deletion_epoch', run.deletion_epoch::text,
            'excluded_records', journal.rec_seqs, 'autoplay', run.autoplay, 'policy_epoch', run.policy_epoch::text);
    WHEN 'renew' THEN
        UPDATE public.dashboard_runs SET lease_until = checked_at + interval '2 minutes'
            WHERE (project_id, id) = (p_project, p_id);
        RETURN '{"status":"renewed"}';
    WHEN 'release', 'abandon' THEN
        UPDATE public.dashboard_runs
            SET status = CASE WHEN p_operation = 'abandon' THEN 'abandoned' ELSE status END,
                lease_token = NULL, lease_until = NULL WHERE (project_id, id) = (p_project, p_id);
        RETURN jsonb_build_object('status', CASE WHEN p_operation = 'abandon' THEN 'abandoned' ELSE 'released' END);
    WHEN 'publication' THEN
        IF completed <> 8 THEN
            RETURN '{"status":"out_of_order"}';
        END IF;
        RETURN jsonb_build_object('status', CASE WHEN can_apply THEN 'apply' ELSE 'suggest' END);
    WHEN 'checkpoint', 'finish' THEN
        IF jsonb_typeof(p_output) IS DISTINCT FROM 'object' OR octet_length(p_output::text) > 65536 THEN
            RETURN '{"status":"invalid_evidence"}';
        END IF;
        IF p_operation = 'finish' THEN
            IF completed <> 8 OR p_published_revision IS DISTINCT FROM published THEN
                RETURN '{"status":"out_of_order"}';
            END IF;
            IF jsonb_typeof(p_output -> 'applied_patches') IS DISTINCT FROM 'array'
                OR (p_published_revision IS NULL AND p_output -> 'applied_patches' <> '[]') THEN
                RETURN '{"status":"invalid_evidence"}';
            END IF;
            UPDATE public.dashboard_runs SET status = 'finished', lease_token = NULL, lease_until = NULL,
                stages = stages || jsonb_build_array(jsonb_build_object(
                    'revision', p_published_revision::text, 'evidence', p_output))
                WHERE (project_id, id) = (p_project, p_id);
            RETURN '{"status":"completed"}';
        END IF;
        IF p_stage IS NULL OR p_stage NOT BETWEEN 1 AND 8 OR p_stage = 2
            OR (p_stage = 3 AND NOT coalesce(p_output ->> 'inputs_hash' COLLATE "C" ~ '^[0-9a-f]{64}$', false))
            OR (p_stage = 4 AND jsonb_typeof(p_output -> 'candidates') IS DISTINCT FROM 'array')
            OR (p_stage = 5 AND jsonb_typeof(p_output -> 'scores') IS DISTINCT FROM 'array')
            OR (p_stage = 6 AND coalesce(jsonb_typeof(p_output -> 'model_output'), '') NOT IN ('object', 'null'))
            OR (p_stage IN (7, 8) AND jsonb_typeof(p_output -> 'dropped') IS DISTINCT FROM 'array')
        THEN
            RETURN '{"status":"invalid_evidence"}';
        END IF;
        IF p_stage IN (7, 8) AND EXISTS (
            SELECT FROM jsonb_array_elements(p_output -> 'dropped') AS item(value)
            WHERE jsonb_typeof(value -> 'reason') IS DISTINCT FROM 'string' OR btrim(value ->> 'reason') = ''
        ) THEN
            RETURN '{"status":"invalid_evidence"}';
        END IF;
        IF p_stage <= completed THEN
            RETURN jsonb_build_object('status', CASE WHEN run.stages -> (p_stage - 1) = p_output
                THEN 'replayed' ELSE 'checkpoint_conflict' END);
        END IF;
        IF p_stage <> completed + 1 THEN
            RETURN '{"status":"out_of_order"}';
        END IF;
        UPDATE public.dashboard_runs
            SET stages = stages || CASE WHEN p_stage = 1 THEN jsonb_build_array(p_output,
                jsonb_build_object('trigger', run.trigger, 'signal', run.signal, 'position_ns', run.signal_position::text))
                ELSE jsonb_build_array(p_output) END
            WHERE (project_id, id) = (p_project, p_id);
        RETURN '{"status":"checkpointed"}';
    ELSE
        RETURN '{"status":"invalid_operation"}';
    END CASE;
END;
$$;

REVOKE ALL ON FUNCTION public.dashboard_run_lock_project(bigint), public.dashboard_run_head(bigint),
    public.dashboard_run_lock_dashboard_insert(), public.dashboard_run_serialize(bigint),
    public.dashboard_set_autoplay(bigint, uuid, public.dashboard_autoplay),
    public.dashboard_run_admit(bigint, uuid, public.dashboard_run_trigger, uuid, jsonb),
    public.dashboard_run_step(bigint, uuid, text, uuid, integer, jsonb, bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.dashboard_set_autoplay(bigint, uuid, public.dashboard_autoplay) TO bind_api;
GRANT EXECUTE ON FUNCTION public.dashboard_run_admit(bigint, uuid, public.dashboard_run_trigger, uuid, jsonb),
    public.dashboard_run_step(bigint, uuid, text, uuid, integer, jsonb, bigint) TO bind_worker;
