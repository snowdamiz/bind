CREATE INDEX drift_report_pulls_inbox ON public.drift_report_pulls (project_id, deletion_epoch, published_report_id DESC)
    WHERE published_report_id IS NOT NULL;
CREATE INDEX drift_reports_inbox_history ON public.drift_reports (project_id, repo_id, pull_number, deletion_epoch, id DESC);

-- Evaluate current browser membership and deletion authority in the same snapshot as the projection.
CREATE FUNCTION public.drift_inbox_epoch(p_project bigint)
RETURNS bigint LANGUAGE sql STABLE SET search_path = pg_catalog
AS $$
    SELECT snapshot.epoch FROM public.projects AS project
    JOIN public.memberships AS member ON member.org_id = project.org_id
    CROSS JOIN LATERAL public.deletion_read_snapshot(project.id) AS snapshot
    WHERE project.id = p_project AND project.id = public.event_visibility_project()
        AND member.user_id = nullif(current_setting('bind.user_id', true), '')::uuid
        AND (project.access = 'org' OR member.role IN ('owner', 'admin'))
        AND snapshot.decision = 'exclude_records'
$$;

CREATE FUNCTION public.drift_inbox_summary(report public.drift_reports, is_current boolean)
RETURNS jsonb LANGUAGE sql STABLE SET search_path = pg_catalog
AS $$
    SELECT jsonb_build_object(
        'report_id', report.id::text,
        'repo_id', report.repo_id::text,
        'pull_number', report.pull_number::text,
        'head_sha', report.head_sha,
        'base_sha', report.base_sha,
        'published_at', to_char(report.published_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
        'finding_count', jsonb_array_length(report.findings),
        'is_current', is_current)
$$;

CREATE FUNCTION public.drift_inbox_page(p_project bigint, p_before bigint)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
AS $$
    WITH scope AS MATERIALIZED (SELECT public.drift_inbox_epoch(p_project) AS epoch), page AS MATERIALIZED (
        SELECT report FROM scope
        JOIN public.drift_report_pulls AS pull ON pull.project_id = p_project AND pull.deletion_epoch = scope.epoch
        JOIN public.project_repositories AS link USING (project_id, repo_id)
        JOIN public.drift_reports AS report ON (report.project_id, report.repo_id, report.pull_number, report.id)
            = (pull.project_id, pull.repo_id, pull.pull_number, pull.published_report_id)
        WHERE (report.head_sha, report.base_sha, report.deletion_epoch) = (pull.head_sha, pull.base_sha, scope.epoch)
            AND (p_before IS NULL OR pull.published_report_id < p_before)
        ORDER BY pull.published_report_id DESC LIMIT 26
    ), numbered AS (
        SELECT report, row_number() OVER (ORDER BY (report).id DESC) AS position FROM page
    )
    SELECT CASE WHEN (SELECT epoch FROM scope) IS NOT NULL THEN jsonb_build_object(
        'reports', coalesce(jsonb_agg(public.drift_inbox_summary(report, true) ORDER BY position)
            FILTER (WHERE position <= 25), '[]'::jsonb),
        'next_before', CASE WHEN count(*) > 25 THEN max((report).id) FILTER (WHERE position = 25)::text END)
    END FROM numbered
$$;

CREATE FUNCTION public.drift_inbox_history(p_project bigint, p_repo bigint, p_pull bigint, p_before bigint)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
AS $$
    WITH scope AS MATERIALIZED (
        SELECT pull, public.drift_inbox_epoch(p_project) AS epoch
        FROM public.drift_report_pulls AS pull JOIN public.project_repositories AS link USING (project_id, repo_id)
        WHERE (pull.project_id, pull.repo_id, pull.pull_number) = (p_project, p_repo, p_pull)
    ), page AS MATERIALIZED (
        SELECT report, coalesce((report.id, report.head_sha, report.base_sha, report.deletion_epoch)
            = ((pull).published_report_id, (pull).head_sha, (pull).base_sha, (pull).deletion_epoch), false) AS is_current
        FROM scope JOIN public.drift_reports AS report ON report.deletion_epoch = scope.epoch
        WHERE (report.project_id, report.repo_id, report.pull_number) = (p_project, p_repo, p_pull)
            AND (p_before IS NULL OR report.id < p_before)
        ORDER BY report.id DESC LIMIT 26
    ), numbered AS (
        SELECT report, is_current, row_number() OVER (ORDER BY (report).id DESC) AS position FROM page
    )
    SELECT CASE WHEN EXISTS (
        SELECT FROM scope JOIN public.drift_reports AS report ON report.deletion_epoch = scope.epoch
        WHERE (report.project_id, report.repo_id, report.pull_number) = (p_project, p_repo, p_pull)
    ) THEN jsonb_build_object(
        'reports', coalesce(jsonb_agg(public.drift_inbox_summary(report, is_current) ORDER BY position)
            FILTER (WHERE position <= 25), '[]'::jsonb),
        'next_before', CASE WHEN count(*) > 25 THEN max((report).id) FILTER (WHERE position = 25)::text END)
    END FROM numbered
$$;

CREATE FUNCTION public.drift_inbox_reference_sample(ids jsonb)
RETURNS jsonb LANGUAGE sql IMMUTABLE STRICT SET search_path = pg_catalog
AS $$
    SELECT coalesce(jsonb_agg(ids -> index ORDER BY index), '[]'::jsonb)
    FROM generate_series(0, least(jsonb_array_length(ids), 25) - 1) AS sample(index)
$$;

CREATE FUNCTION public.drift_inbox_finding(fact jsonb, ordinal bigint)
RETURNS jsonb LANGUAGE sql IMMUTABLE SET search_path = pg_catalog
AS $$
    SELECT jsonb_build_object(
        'ordinal', ordinal::text,
        'kind', fact ->> 'kind',
        'level', fact ->> 'level',
        'base_site_id', fact ->> 'base_site_id',
        'head_site_id', fact ->> 'head_site_id',
        'base_hole', fact ->> 'base_hole',
        'head_hole', fact ->> 'head_hole',
        'template_id', fact ->> 'template_id',
        'event_type_id', CASE WHEN octet_length(fact ->> 'event_type_id') <= 128 THEN fact ->> 'event_type_id' END,
        'field_id', CASE WHEN octet_length(fact ->> 'field_id') <= 128 THEN fact ->> 'field_id' END,
        'registry_ids_omitted', greatest(octet_length(fact ->> 'event_type_id'), octet_length(fact ->> 'field_id'), 0) > 128,
        'pii_class', fact ->> 'pii_class',
        'item_ids', public.drift_inbox_reference_sample(items),
        'item_count', jsonb_array_length(items),
        'alert_rule_ids', public.drift_inbox_reference_sample(rules),
        'alert_rule_count', jsonb_array_length(rules))
    FROM (VALUES (nullif(fact -> 'item_ids', 'null'::jsonb), nullif(fact -> 'alert_rule_ids', 'null'::jsonb))) AS refs(items, rules)
$$;

CREATE FUNCTION public.drift_inbox_report(p_project bigint, p_repo bigint, p_pull bigint, p_report bigint, p_after integer)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
AS $$
    SELECT jsonb_build_object(
        'report', public.drift_inbox_summary(report, coalesce((report.id, report.head_sha, report.base_sha, report.deletion_epoch)
            = (pull.published_report_id, pull.head_sha, pull.base_sha, pull.deletion_epoch), false))
            || jsonb_build_object('merge_base_sha', report.merge_base_sha),
        'findings', (
            SELECT coalesce(jsonb_agg(public.drift_inbox_finding(report.findings -> ((ordinal - 1)::integer), ordinal)
                ORDER BY ordinal), '[]'::jsonb)
            FROM generate_series(p_after::bigint + 1, least(p_after::bigint + 20, size.count)) AS finding(ordinal)
        ),
        'next_after_finding', CASE WHEN p_after::bigint + 20 < size.count THEN (p_after::bigint + 20)::text END)
    FROM public.drift_reports AS report
    JOIN public.drift_report_pulls AS pull USING (project_id, repo_id, pull_number)
    JOIN public.project_repositories AS link USING (project_id, repo_id)
    CROSS JOIN LATERAL (SELECT jsonb_array_length(report.findings) AS count) AS size
    WHERE (report.project_id, report.repo_id, report.pull_number, report.id) = (p_project, p_repo, p_pull, p_report)
        AND report.deletion_epoch = public.drift_inbox_epoch(p_project) AND p_after >= 0
$$;

REVOKE ALL ON FUNCTION public.drift_inbox_epoch(bigint),
    public.drift_inbox_summary(public.drift_reports, boolean), public.drift_inbox_reference_sample(jsonb),
    public.drift_inbox_finding(jsonb, bigint), public.drift_inbox_page(bigint, bigint),
    public.drift_inbox_history(bigint, bigint, bigint, bigint),
    public.drift_inbox_report(bigint, bigint, bigint, bigint, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.drift_inbox_page(bigint, bigint),
    public.drift_inbox_history(bigint, bigint, bigint, bigint),
    public.drift_inbox_report(bigint, bigint, bigint, bigint, integer) TO bind_api;
