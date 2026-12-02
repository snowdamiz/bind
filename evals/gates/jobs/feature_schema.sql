CREATE SCHEMA bind_features;

CREATE TABLE bind_features.business (label text PRIMARY KEY);
CREATE TABLE bind_features.counters (job_id uuid PRIMARY KEY, value integer NOT NULL);
CREATE TABLE bind_features.effects (effect_key text PRIMARY KEY, job_id uuid NOT NULL);
CREATE TABLE bind_features.attempts (
    seq bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    job_id uuid NOT NULL,
    context jsonb NOT NULL,
    recorded_at_ms bigint NOT NULL,
    applied boolean NOT NULL
);

-- Unlike the original soak, a snooze can repeat an attempt NUMBER. Record
-- every invocation, including snoozes, independently of the durable effect.
CREATE FUNCTION bind_features.record_attempt(p_context jsonb)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    job_id uuid := (p_context->>'id')::uuid;
    applied boolean;
BEGIN
    INSERT INTO bind_features.effects VALUES (p_context->>'effect_key', job_id)
    ON CONFLICT (effect_key) DO NOTHING;
    applied := FOUND;
    IF applied THEN
        INSERT INTO bind_features.counters AS c VALUES (job_id, 1)
        ON CONFLICT ON CONSTRAINT counters_pkey DO UPDATE SET value = c.value + 1;
    END IF;
    INSERT INTO bind_features.attempts (job_id, context, recorded_at_ms, applied)
    VALUES (job_id, p_context, mesh_jobs.now_ms(), applied);
    RETURN applied;
END;
$$;
