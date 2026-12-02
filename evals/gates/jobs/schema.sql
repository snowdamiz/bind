CREATE SCHEMA bind_soak;

CREATE TABLE bind_soak.counters (
    id integer PRIMARY KEY,
    queue text NOT NULL,
    fault text NOT NULL,
    value integer NOT NULL DEFAULT 0
);

INSERT INTO bind_soak.counters (id, queue, fault)
SELECT id,
       CASE id WHEN 1 THEN 'owner_a' WHEN 2 THEN 'owner_b' WHEN 3 THEN 'child' ELSE 'default' END,
       CASE WHEN id IN (1, 2) THEN 'owner_kill'
            WHEN id = 3 THEN 'attempt_kill'
            WHEN id = 4 OR id % 100 = 0 THEN 'fail'
            ELSE 'none' END
FROM generate_series(1, :jobs) AS ids(id);

CREATE TABLE bind_soak.effects (
    effect_key text PRIMARY KEY,
    counter_id integer NOT NULL REFERENCES bind_soak.counters,
    job_id uuid NOT NULL
);

CREATE TABLE bind_soak.attempts (
    counter_id integer NOT NULL REFERENCES bind_soak.counters,
    attempt integer NOT NULL,
    job_id uuid NOT NULL,
    effect_key text NOT NULL REFERENCES bind_soak.effects,
    applied boolean NOT NULL,
    PRIMARY KEY (counter_id, attempt)
);

CREATE FUNCTION bind_soak.apply_attempt(p_counter integer, p_attempt integer, p_job uuid, p_key text)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    applied boolean;
    fault text;
BEGIN
    SELECT c.fault INTO STRICT fault FROM bind_soak.counters c WHERE c.id = p_counter;
    INSERT INTO bind_soak.effects VALUES (p_key, p_counter, p_job)
    ON CONFLICT (effect_key) DO NOTHING;
    applied := FOUND;
    IF applied THEN
        UPDATE bind_soak.counters SET value = value + 1 WHERE id = p_counter;
    END IF;
    INSERT INTO bind_soak.attempts VALUES (p_counter, p_attempt, p_job, p_key, applied);
    RETURN CASE WHEN p_attempt > 1 THEN 'none'
                WHEN fault IN ('owner_kill', 'attempt_kill') THEN 'hold'
                ELSE fault END;
END;
$$;
