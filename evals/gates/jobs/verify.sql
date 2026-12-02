WITH jobs AS MATERIALIZED (
    SELECT j.*, (j.args->>'counter_id')::integer AS counter_id,
           mesh_jobs.effect_key(j) AS effect_key,
           j.errors->0->>'reason' AS first_error
    FROM mesh_jobs.jobs j
    WHERE j.namespace = 'bind_soak'
), per_counter AS (
    SELECT c.id, c.value, c.fault, c.queue, j.id AS job_id, j.state, j.attempt,
           j.run, j.worker, j.version, j.lease_token, j.lease_expires_at_ms, j.finished_at_ms,
           j.queue AS job_queue, j.effect_key, j.errors, j.first_error,
           CASE WHEN c.fault = 'none' THEN 1 ELSE 2 END AS expected_attempts,
           r.receipt, e.effect_key AS recorded_effect, e.job_id AS effect_job,
           a1.job_id AS first_job, a1.effect_key AS first_effect, a1.applied AS first_applied,
           a2.job_id AS second_job, a2.effect_key AS second_effect, a2.applied AS second_applied
    FROM bind_soak.counters c
    LEFT JOIN jobs j ON j.counter_id = c.id
    LEFT JOIN mesh_jobs.receipts r ON r.namespace = 'bind_soak' AND r.request_key = c.id::text
    LEFT JOIN bind_soak.effects e ON e.effect_key = j.effect_key AND e.counter_id = c.id
    LEFT JOIN bind_soak.attempts a1 ON a1.counter_id = c.id AND a1.attempt = 1
    LEFT JOIN bind_soak.attempts a2 ON a2.counter_id = c.id AND a2.attempt = 2
)
SELECT jsonb_build_object(
    'jobs', (SELECT count(*) FROM mesh_jobs.jobs),
    'receipts', (SELECT count(*) FROM mesh_jobs.receipts),
    'counters', (SELECT count(*) FROM bind_soak.counters),
    'effects', (SELECT count(*) FROM bind_soak.effects),
    'attempts', (SELECT count(*) FROM bind_soak.attempts),
    'increments', (SELECT sum(value) FROM bind_soak.counters),
    'counter_violations', (SELECT count(*) FROM bind_soak.counters WHERE value <> 1),
    'incomplete', (SELECT count(*) FROM mesh_jobs.jobs WHERE state <> 'completed'),
    'leases', (SELECT count(*) FROM mesh_jobs.jobs
               WHERE lease_token IS NOT NULL OR lease_expires_at_ms IS NOT NULL),
    'job_violations', count(*) FILTER (WHERE job_id IS NULL OR run <> 1 OR worker <> 'increment'
        OR version <> 1 OR job_queue <> queue OR state <> 'completed' OR finished_at_ms IS NULL
        OR receipt->>'id' IS DISTINCT FROM job_id::text
        OR receipt->>'inserted' IS DISTINCT FROM 'true'
        OR receipt->>'effect_key' IS DISTINCT FROM effect_key),
    'effect_violations', count(*) FILTER (WHERE recorded_effect IS NULL
        OR effect_job IS DISTINCT FROM job_id
        OR first_job IS DISTINCT FROM job_id OR first_effect IS DISTINCT FROM effect_key
        OR first_applied IS DISTINCT FROM true
        OR (expected_attempts = 1 AND second_job IS NOT NULL)
        OR (expected_attempts = 2 AND (second_job IS DISTINCT FROM job_id
            OR second_effect IS DISTINCT FROM effect_key OR second_applied IS DISTINCT FROM false))),
    'attempt_violations', count(*) FILTER (WHERE attempt IS DISTINCT FROM expected_attempts
        OR jsonb_array_length(errors) <> expected_attempts - 1
        OR (expected_attempts = 2 AND errors->0->>'attempt' IS DISTINCT FROM '1')
        OR (fault = 'none' AND first_error IS NOT NULL)
        OR (fault = 'fail' AND first_error IS DISTINCT FROM 'bind injected failure after effect commit')
        OR (fault = 'owner_kill' AND first_error IS DISTINCT FROM 'lease expired')
        OR (fault = 'attempt_kill' AND coalesce(first_error, '') NOT LIKE 'job handler process exited:%SIGKILL%')),
    'handler_failures', count(*) FILTER (WHERE fault = 'fail'
        AND first_error = 'bind injected failure after effect commit'),
    'owner_recoveries', count(*) FILTER (WHERE fault = 'owner_kill' AND first_error = 'lease expired'),
    'attempt_kills', count(*) FILTER (WHERE fault = 'attempt_kill'
        AND first_error LIKE 'job handler process exited:%SIGKILL%'),
    'states', (SELECT coalesce(jsonb_object_agg(state, n), '{}'::jsonb)
               FROM (SELECT state, count(*) n FROM mesh_jobs.jobs GROUP BY state) totals)
)
FROM per_counter;
