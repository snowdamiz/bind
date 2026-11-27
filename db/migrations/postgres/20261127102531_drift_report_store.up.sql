CREATE FUNCTION public.drift_report_id_list(ids jsonb, pattern text)
RETURNS boolean LANGUAGE sql IMMUTABLE SET search_path = pg_catalog
AS $$
    SELECT CASE jsonb_typeof(ids)
        WHEN 'null' THEN true
        WHEN 'array' THEN NOT EXISTS (
            SELECT FROM jsonb_array_elements(ids) AS entry(id)
            WHERE jsonb_typeof(entry.id) <> 'string' OR (entry.id #>> '{}') COLLATE "C" !~ pattern
        )
        ELSE false
    END
$$;

CREATE FUNCTION public.drift_report_finding_valid(fact jsonb)
RETURNS boolean LANGUAGE sql IMMUTABLE SET search_path = pg_catalog
AS $$
    SELECT CASE WHEN jsonb_typeof(fact) = 'object' THEN (
        fact ?& keys
        AND fact - keys = '{}'::jsonb
        AND fact ->> 'kind' IN ('callsite_added', 'reworded', 'field_added', 'field_changed',
            'field_removed', 'callsite_removed', 'severity_changed', 'became_dynamic', 'pii_added')
        AND fact ->> 'level' IN ('info', 'warning', 'breaking')
        AND NOT EXISTS (
            SELECT FROM unnest(ARRAY['base_site_id', 'head_site_id', 'template_id']) AS key(name)
            WHERE NOT CASE jsonb_typeof(fact -> key.name)
                WHEN 'null' THEN true
                WHEN 'string' THEN CASE WHEN (fact ->> key.name) COLLATE "C" ~ '^(0|[1-9][0-9]{0,19})$'
                    THEN (fact ->> key.name)::numeric <= 18446744073709551615 ELSE false END
                ELSE false END
        )
        AND NOT EXISTS (
            SELECT FROM unnest(ARRAY['base_hole', 'head_hole']) AS key(name)
            WHERE NOT CASE jsonb_typeof(fact -> key.name)
                WHEN 'null' THEN true
                WHEN 'number' THEN (fact ->> key.name) COLLATE "C" ~ '^(0|[1-9][0-9]{0,18})$'
                    AND (fact ->> key.name)::numeric <= 9223372036854775807
                ELSE false END
        )
        AND (fact ->> 'base_site_id' IS NOT NULL OR fact ->> 'head_site_id' IS NOT NULL)
        AND (fact ->> 'base_hole' IS NULL OR fact ->> 'base_site_id' IS NOT NULL)
        AND (fact ->> 'head_hole' IS NULL OR fact ->> 'head_site_id' IS NOT NULL)
        AND CASE WHEN fact ->> 'kind' = 'pii_added' THEN
            fact ->> 'pii_class' IN ('pseudonymous_id', 'email', 'phone', 'ip', 'name', 'address', 'secret', 'free_text')
            ELSE fact ->> 'pii_class' IS NULL END
        AND CASE WHEN fact ->> 'template_id' IS NULL THEN
            fact ->> 'event_type_id' IS NULL AND fact ->> 'field_id' IS NULL
            AND fact ->> 'item_ids' IS NULL AND fact ->> 'alert_rule_ids' IS NULL
            ELSE (fact ->> 'event_type_id') COLLATE "C" ~ '^evt_[A-Za-z0-9]+$'
                AND (fact ->> 'field_id' IS NULL OR (fact ->> 'field_id') COLLATE "C" ~ '^fld_[A-Za-z0-9]+$')
            END
        AND (fact ->> 'item_ids' IS NULL) = (fact ->> 'alert_rule_ids' IS NULL)
        AND public.drift_report_id_list(fact -> 'item_ids', '^itm_[A-Za-z0-9]{4,64}$')
        AND public.drift_report_id_list(fact -> 'alert_rule_ids', '^alr_[A-Za-z0-9]{4,64}$')
    ) IS TRUE ELSE false END
    FROM (VALUES (ARRAY['kind', 'level', 'base_site_id', 'head_site_id', 'base_hole', 'head_hole',
        'template_id', 'event_type_id', 'field_id', 'pii_class', 'item_ids', 'alert_rule_ids'])) AS shape(keys)
$$;

CREATE FUNCTION public.drift_report_findings_valid(facts jsonb)
RETURNS boolean LANGUAGE sql IMMUTABLE SET search_path = pg_catalog
AS $$
    SELECT CASE WHEN jsonb_typeof(facts) = 'array' THEN
        NOT EXISTS (
            SELECT FROM jsonb_array_elements(facts) AS finding(fact)
            WHERE NOT public.drift_report_finding_valid(finding.fact)
        )
        ELSE false END
$$;

CREATE TABLE public.drift_reports (
    project_id bigint NOT NULL,
    repo_id bigint NOT NULL,
    pull_number bigint NOT NULL CHECK (pull_number > 0),
    id bigint GENERATED ALWAYS AS IDENTITY,
    head_sha public.repo_git_sha NOT NULL,
    base_sha public.repo_git_sha NOT NULL,
    deletion_epoch bigint NOT NULL CHECK (deletion_epoch >= 0),
    merge_base_sha public.repo_git_sha,
    findings jsonb NOT NULL CHECK (public.drift_report_findings_valid(findings)),
    published_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (project_id, repo_id, pull_number, id),
    UNIQUE (project_id, repo_id, pull_number, head_sha, base_sha, deletion_epoch),
    FOREIGN KEY (project_id, repo_id) REFERENCES public.project_repositories ON DELETE CASCADE,
    CHECK (merge_base_sha IS NOT NULL OR findings = '[]'::jsonb)
);

CREATE TABLE public.drift_report_pulls (
    project_id bigint NOT NULL,
    repo_id bigint NOT NULL,
    pull_number bigint NOT NULL CHECK (pull_number > 0),
    attempt_id uuid NOT NULL,
    head_sha public.repo_git_sha NOT NULL,
    base_sha public.repo_git_sha NOT NULL,
    deletion_epoch bigint NOT NULL CHECK (deletion_epoch >= 0),
    published_report_id bigint,
    PRIMARY KEY (project_id, repo_id, pull_number),
    FOREIGN KEY (project_id, repo_id) REFERENCES public.project_repositories ON DELETE CASCADE,
    FOREIGN KEY (project_id, repo_id, pull_number, published_report_id)
        REFERENCES public.drift_reports DEFERRABLE INITIALLY DEFERRED
);

ALTER TABLE public.drift_reports ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.drift_reports FORCE ROW LEVEL SECURITY;
CREATE POLICY project_scope ON public.drift_reports
    USING (project_id = (SELECT public.event_visibility_project()));
ALTER TABLE public.drift_report_pulls ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.drift_report_pulls FORCE ROW LEVEL SECURITY;
CREATE POLICY project_scope ON public.drift_report_pulls
    USING (project_id = (SELECT public.event_visibility_project()));

-- Hold the journal and the repository link through the transaction. The link
-- lock conflicts with unlink, including a delete followed by reinsertion.
CREATE FUNCTION public.drift_report_lock_authority(p_project bigint, p_repo bigint)
RETURNS bigint LANGUAGE plpgsql VOLATILE SET search_path = pg_catalog
AS $$
DECLARE
    active_epoch bigint;
BEGIN
    SELECT journal.epoch INTO active_epoch
    FROM public.field_stats_lock_deletion_snapshot(p_project) AS journal
    WHERE journal.decision = 'exclude_records';
    IF NOT FOUND THEN
        RETURN NULL;
    END IF;
    PERFORM FROM public.project_repositories AS repo
    WHERE (repo.project_id, repo.repo_id) = (p_project, p_repo)
    FOR KEY SHARE;
    IF NOT FOUND THEN
        RETURN NULL;
    END IF;
    RETURN active_epoch;
END;
$$;

CREATE FUNCTION public.drift_report_begin(
    p_project bigint, p_repo bigint, p_pull bigint, p_head public.repo_git_sha, p_base public.repo_git_sha
) RETURNS TABLE (attempt_id uuid, deletion_epoch bigint)
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    active_epoch bigint := public.drift_report_lock_authority(p_project, p_repo);
    admission public.drift_report_pulls%ROWTYPE;
BEGIN
    IF active_epoch IS NULL THEN
        RETURN;
    END IF;
    IF p_pull IS NULL OR p_pull <= 0 OR p_head IS NULL OR p_base IS NULL THEN
        RAISE EXCEPTION 'invalid drift pull observation' USING ERRCODE = '22023';
    END IF;
    INSERT INTO public.drift_report_pulls AS pull
        (project_id, repo_id, pull_number, head_sha, base_sha, deletion_epoch, attempt_id)
    VALUES (p_project, p_repo, p_pull, p_head, p_base, active_epoch, gen_random_uuid())
    ON CONFLICT (project_id, repo_id, pull_number) DO NOTHING;

    -- A retry of the current admission keeps its token. Revisiting an earlier
    -- basis after another admission issues a new token.
    SELECT * INTO STRICT admission
    FROM public.drift_report_pulls AS pull
    WHERE (pull.project_id, pull.repo_id, pull.pull_number) = (p_project, p_repo, p_pull)
    FOR UPDATE;
    IF (admission.head_sha, admission.base_sha, admission.deletion_epoch)
        IS DISTINCT FROM (p_head, p_base, active_epoch)
    THEN
        admission.attempt_id := gen_random_uuid();
        UPDATE public.drift_report_pulls AS pull
        SET (head_sha, base_sha, deletion_epoch, attempt_id) = (p_head, p_base, active_epoch, admission.attempt_id)
        WHERE (pull.project_id, pull.repo_id, pull.pull_number) = (p_project, p_repo, p_pull);
    END IF;
    RETURN QUERY SELECT admission.attempt_id, active_epoch;
END;
$$;

CREATE FUNCTION public.drift_report_publish(
    p_project bigint, p_repo bigint, p_pull bigint, p_attempt uuid, p_epoch bigint,
    p_head public.repo_git_sha, p_base public.repo_git_sha, p_merge_base public.repo_git_sha, p_findings jsonb
) RETURNS TABLE (outcome text, report_id bigint)
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = pg_catalog
AS $$
DECLARE
    active_epoch bigint := public.drift_report_lock_authority(p_project, p_repo);
    admission public.drift_report_pulls%ROWTYPE;
    stored_id bigint;
    published boolean;
BEGIN
    IF active_epoch IS NULL OR active_epoch IS DISTINCT FROM p_epoch THEN
        RETURN QUERY SELECT 'authority_changed'::text, NULL::bigint;
        RETURN;
    END IF;

    SELECT * INTO admission FROM public.drift_report_pulls AS pull
    WHERE (pull.project_id, pull.repo_id, pull.pull_number) = (p_project, p_repo, p_pull)
    FOR UPDATE;
    IF NOT FOUND OR admission.attempt_id IS DISTINCT FROM p_attempt
        OR admission.deletion_epoch IS DISTINCT FROM p_epoch
    THEN
        RETURN QUERY SELECT 'superseded'::text, NULL::bigint;
        RETURN;
    END IF;
    IF (admission.head_sha, admission.base_sha) IS DISTINCT FROM (p_head, p_base) THEN
        RETURN QUERY SELECT 'pull_changed'::text, NULL::bigint;
        RETURN;
    END IF;
    SELECT report.id INTO stored_id FROM public.drift_reports AS report
    WHERE (report.project_id, report.repo_id, report.pull_number, report.head_sha, report.base_sha,
        report.deletion_epoch) = (p_project, p_repo, p_pull, p_head, p_base, p_epoch);
    published := NOT FOUND;
    IF published THEN
        BEGIN
            INSERT INTO public.drift_reports
                (project_id, repo_id, pull_number, head_sha, base_sha, deletion_epoch, merge_base_sha, findings)
            VALUES (p_project, p_repo, p_pull, p_head, p_base, p_epoch, p_merge_base, p_findings)
            RETURNING id INTO stored_id;
        EXCEPTION WHEN check_violation OR not_null_violation THEN
            -- A constraint error can include the proposed row in its detail.
            RAISE EXCEPTION 'invalid drift report findings' USING ERRCODE = '22023';
        END;
    END IF;
    UPDATE public.drift_report_pulls AS pull SET published_report_id = stored_id
    WHERE (pull.project_id, pull.repo_id, pull.pull_number) = (p_project, p_repo, p_pull)
      AND pull.published_report_id IS DISTINCT FROM stored_id;
    RETURN QUERY SELECT CASE WHEN published THEN 'published' ELSE 'already_published' END, stored_id;
END;
$$;

CREATE FUNCTION public.drift_report_receipt(
    p_project bigint, p_repo bigint, p_pull bigint, p_head public.repo_git_sha,
    p_base public.repo_git_sha, p_epoch bigint
) RETURNS bigint LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = pg_catalog
AS $$
BEGIN
    IF p_epoch IS NULL OR public.drift_report_lock_authority(p_project, p_repo) IS DISTINCT FROM p_epoch THEN
        RETURN NULL;
    END IF;
    RETURN (
        SELECT report.id FROM public.drift_reports AS report
        WHERE (report.project_id, report.repo_id, report.pull_number, report.head_sha, report.base_sha,
            report.deletion_epoch) = (p_project, p_repo, p_pull, p_head, p_base, p_epoch)
    );
END;
$$;

REVOKE ALL ON public.drift_report_pulls, public.drift_reports FROM PUBLIC;
REVOKE ALL ON FUNCTION public.drift_report_id_list(jsonb, text),
    public.drift_report_finding_valid(jsonb), public.drift_report_findings_valid(jsonb),
    public.drift_report_lock_authority(bigint, bigint),
    public.drift_report_begin(bigint, bigint, bigint, public.repo_git_sha, public.repo_git_sha),
    public.drift_report_publish(bigint, bigint, bigint, uuid, bigint, public.repo_git_sha, public.repo_git_sha,
        public.repo_git_sha, jsonb),
    public.drift_report_receipt(bigint, bigint, bigint, public.repo_git_sha, public.repo_git_sha, bigint)
FROM PUBLIC;
GRANT EXECUTE ON FUNCTION
    public.drift_report_begin(bigint, bigint, bigint, public.repo_git_sha, public.repo_git_sha),
    public.drift_report_publish(bigint, bigint, bigint, uuid, bigint, public.repo_git_sha, public.repo_git_sha,
        public.repo_git_sha, jsonb),
    public.drift_report_receipt(bigint, bigint, bigint, public.repo_git_sha, public.repo_git_sha, bigint)
TO bind_worker;
