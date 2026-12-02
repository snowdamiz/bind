WITH jobs AS MATERIALIZED (
    SELECT j.*, mesh_jobs.effect_key(j) AS effect_key
    FROM mesh_jobs.jobs j WHERE j.namespace = 'bind_features'
)
SELECT jsonb_build_object(
    'jobs', (SELECT count(*) FROM jobs),
    'incomplete', (SELECT count(*) FROM jobs WHERE state <> 'completed'),
    'leases', (SELECT count(*) FROM jobs WHERE lease_token IS NOT NULL OR lease_expires_at_ms IS NOT NULL),
    'counters', (SELECT count(*) FROM bind_features.counters),
    'increments', (SELECT coalesce(sum(value), 0) FROM bind_features.counters),
    'counter_violations', (SELECT count(*) FROM jobs j FULL JOIN bind_features.counters c ON j.id = c.job_id
        WHERE j.id IS NULL OR c.value IS DISTINCT FROM 1),
    'effects', (SELECT count(*) FROM bind_features.effects),
    'effect_violations', (SELECT count(*) FROM jobs j FULL JOIN bind_features.effects e
        ON j.id = e.job_id AND j.effect_key = e.effect_key WHERE j.id IS NULL OR e.effect_key IS NULL),
    'attempts', (SELECT count(*) FROM bind_features.attempts),
    'receipts', (SELECT coalesce(jsonb_object_agg(request_key, receipt), '{}'::jsonb)
        FROM mesh_jobs.receipts WHERE namespace = 'bind_features'),
    'business', (SELECT coalesce(jsonb_agg(label ORDER BY label), '[]'::jsonb) FROM bind_features.business),
    'schedules', (SELECT count(*) FROM mesh_jobs.cron_schedules WHERE namespace = 'bind_features')
);
