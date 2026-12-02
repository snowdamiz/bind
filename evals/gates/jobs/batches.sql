SELECT jsonb_agg(jsonb_build_object(
    'worker', 'increment',
    'queue', queue,
    'args', jsonb_build_object('counter_id', id),
    'request_key', id::text,
    'max_attempts', 4,
    'timeout_ms', 60000,
    'backoff_base_ms', 200,
    'backoff_max_ms', 200
) ORDER BY id)
FROM bind_soak.counters
GROUP BY (id - 1) / 128
ORDER BY (id - 1) / 128;
