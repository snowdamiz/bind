CREATE ROLE bind_test_api NOLOGIN;
GRANT SELECT, INSERT, UPDATE, DELETE ON organizations, memberships, projects, environments, ingest_keys
    TO bind_test_api;
GRANT SELECT, INSERT ON audit_log TO bind_test_api;

-- Also exercise the FK boundary with a worker that can delete organizations.
CREATE ROLE bind_test_worker NOLOGIN;
GRANT SELECT, DELETE ON organizations TO bind_test_worker;
GRANT SELECT, INSERT ON audit_log TO bind_test_worker;

CREATE ROLE bind_gateway NOLOGIN;
GRANT SELECT (key_id, key_hash, project_id, key_type, env, service, daily_byte_cap)
    ON ingest_keys TO bind_gateway;

INSERT INTO organizations (id, slug, name) VALUES
    ('00000000-0000-0000-0000-000000000001', 'one', 'Organization One'),
    ('00000000-0000-0000-0000-000000000002', 'two', 'Organization Two');
INSERT INTO users (id) VALUES ('00000000-0000-0000-0000-000000000003');
INSERT INTO memberships (org_id, user_id, role) VALUES
    ('00000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-000000000003', 'owner'),
    ('00000000-0000-0000-0000-000000000002', '00000000-0000-0000-0000-000000000003', 'viewer');
INSERT INTO sessions (token_hash, user_id)
    VALUES (sha256('session'::bytea), '00000000-0000-0000-0000-000000000003');
INSERT INTO projects (org_id, slug, name) VALUES
    ('00000000-0000-0000-0000-000000000001', 'project', 'Project One'),
    ('00000000-0000-0000-0000-000000000002', 'project', 'Project Two');
INSERT INTO environments (project_id, name) VALUES (1, 'production'), (2, 'staging');

DO $$
BEGIN
    BEGIN
        INSERT INTO sessions (token_hash, user_id)
            VALUES ('raw'::bytea, '00000000-0000-0000-0000-000000000003');
        RAISE EXCEPTION 'malformed session hash accepted';
    EXCEPTION WHEN check_violation THEN NULL;
    END;
    BEGIN
        INSERT INTO projects (id, org_id, slug, name) OVERRIDING SYSTEM VALUE
            VALUES (4294967296, '00000000-0000-0000-0000-000000000001', 'invalid', 'Invalid');
        RAISE EXCEPTION 'project id overflow accepted';
    EXCEPTION WHEN check_violation THEN NULL;
    END;
    BEGIN
        UPDATE memberships SET role = 'superuser';
        RAISE EXCEPTION 'unknown membership role accepted';
    EXCEPTION WHEN check_violation THEN NULL;
    END;
END;
$$;

SET LOCAL ROLE bind_test_migrator;
DO $$
BEGIN
    IF EXISTS (SELECT FROM organizations) THEN
        RAISE EXCEPTION 'unscoped owner bypassed forced row-level security';
    END IF;
END;
$$;

SET LOCAL ROLE bind_test_api;
DO $$
BEGIN
    IF EXISTS (SELECT FROM organizations) OR EXISTS (SELECT FROM projects)
       OR EXISTS (SELECT FROM memberships) OR EXISTS (SELECT FROM environments) THEN
        RAISE EXCEPTION 'unscoped reads returned tenant data';
    END IF;
END;
$$;

SET LOCAL bind.org_id = '00000000-0000-0000-0000-000000000001';
SET LOCAL bind.project_id = '1';
INSERT INTO ingest_keys (key_id, key_hash, project_id, key_type, slot, env, service) VALUES
    ('public01', sha256('public-1'::bytea), 1, 'public', 1, 'production', 'mobile'),
    ('public02', sha256('public-2'::bytea), 1, 'public', 2, 'production', 'mobile'),
    ('server01', sha256('server-1'::bytea), 1, 'server', 1, NULL, NULL);
DO $$
BEGIN
    IF (SELECT array_agg(slug) FROM organizations) IS DISTINCT FROM ARRAY['one']
       OR (SELECT array_agg(id) FROM projects) IS DISTINCT FROM ARRAY[1::bigint]
       OR (SELECT array_agg(role) FROM memberships) IS DISTINCT FROM ARRAY['owner']
       OR (SELECT array_agg(name) FROM environments) IS DISTINCT FROM ARRAY['production'] THEN
        RAISE EXCEPTION 'wrong tenant rows visible';
    END IF;
    BEGIN
        INSERT INTO environments (project_id, name) VALUES (2, 'foreign');
        RAISE EXCEPTION 'foreign project write accepted';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
    BEGIN
        INSERT INTO ingest_keys (key_id, key_hash, project_id, key_type, slot, env, service)
            VALUES ('public03', sha256('public-3'::bytea), 1, 'public', 1, 'production', 'mobile');
        RAISE EXCEPTION 'third active key accepted';
    EXCEPTION WHEN unique_violation THEN NULL;
    END;
    BEGIN
        INSERT INTO ingest_keys (key_id, key_hash, project_id, key_type, slot, env)
            VALUES ('public04', sha256('public-4'::bytea), 1, 'public', 1, 'production');
        RAISE EXCEPTION 'unbound public key accepted';
    EXCEPTION WHEN check_violation THEN NULL;
    END;
    BEGIN
        INSERT INTO ingest_keys (key_id, key_hash, project_id, key_type, slot, env)
            VALUES ('server02', sha256('server-2'::bytea), 1, 'server', 2, 'staging');
        RAISE EXCEPTION 'another project environment accepted';
    EXCEPTION WHEN foreign_key_violation THEN NULL;
    END;
END;
$$;
UPDATE ingest_keys SET revoked_at = CURRENT_TIMESTAMP WHERE key_id = 'public01';
INSERT INTO ingest_keys (key_id, key_hash, project_id, key_type, slot, env, service)
    VALUES ('public03', sha256('public-3'::bytea), 1, 'public', 1, 'production', 'mobile');

INSERT INTO audit_log (org_id, project_id, actor_type, actor_id, action, target_type) VALUES
    ('00000000-0000-0000-0000-000000000001', 1, 'user', '00000000-0000-0000-0000-000000000003',
     'create', 'project');
DO $$
DECLARE
    failed_constraint text;
BEGIN
    IF has_table_privilege('audit_log', 'UPDATE')
       OR has_table_privilege('audit_log', 'DELETE')
       OR has_table_privilege('audit_log', 'TRUNCATE') THEN
        RAISE EXCEPTION 'audit log grants allow mutation';
    END IF;
    BEGIN
        DELETE FROM organizations WHERE slug = 'one';
        RAISE EXCEPTION 'API organization deletion erased audit history';
    -- PostgreSQL 18 reports RESTRICT as SQLSTATE 23001; older versions
    -- report the same constraint as foreign_key_violation (23503).
    EXCEPTION WHEN foreign_key_violation OR SQLSTATE '23001' THEN
        GET STACKED DIAGNOSTICS failed_constraint = CONSTRAINT_NAME;
        IF failed_constraint IS DISTINCT FROM 'audit_log_org_id_fkey' THEN
            RAISE;
        END IF;
    END;
    IF (SELECT count(*) FROM organizations) <> 1 OR (SELECT count(*) FROM projects) <> 1
       OR (SELECT count(*) FROM memberships) <> 1 OR (SELECT count(*) FROM audit_log) <> 1 THEN
        RAISE EXCEPTION 'denied organization deletion lost tenant rows';
    END IF;
    BEGIN
        INSERT INTO audit_log (org_id, actor_type, action, target_type)
            VALUES ('00000000-0000-0000-0000-000000000002', 'system', 'invalid', 'project');
        RAISE EXCEPTION 'foreign audit append accepted';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
END;
$$;

SET LOCAL bind.org_id = '00000000-0000-0000-0000-000000000002';
SET LOCAL bind.project_id = '2';
INSERT INTO ingest_keys (key_id, key_hash, project_id, key_type, slot)
    VALUES ('server03', sha256('server-3'::bytea), 2, 'server', 1);
DO $$
BEGIN
    IF EXISTS (SELECT FROM audit_log) OR (SELECT array_agg(key_id) FROM ingest_keys) IS DISTINCT FROM ARRAY['server03'] THEN
        RAISE EXCEPTION 'foreign keys or audit rows visible';
    END IF;
END;
$$;

SET LOCAL ROLE bind_gateway;
SET LOCAL bind.project_id = '1';
DO $$
BEGIN
    IF (SELECT array_agg(key_id ORDER BY key_id) FROM ingest_keys)
       IS DISTINCT FROM ARRAY['public02', 'public03', 'server01', 'server03'] THEN
        RAISE EXCEPTION 'gateway did not get just the active cross-project keys';
    END IF;
    IF has_table_privilege('ingest_keys', 'UPDATE') OR has_table_privilege('sessions', 'SELECT') THEN
        RAISE EXCEPTION 'gateway has excess privileges';
    END IF;
END;
$$;

SET LOCAL ROLE bind_test_api;
SET LOCAL bind.org_id = '00000000-0000-0000-0000-000000000001';
DELETE FROM projects WHERE id = 1;
INSERT INTO audit_log (org_id, project_id, actor_type, action, target_type, metadata)
    VALUES ('00000000-0000-0000-0000-000000000001', 1, 'system', 'delete.complete',
            'project', '{"rows": 42}');
DO $$
BEGIN
    IF EXISTS (SELECT FROM projects) OR EXISTS (SELECT FROM environments) OR EXISTS (SELECT FROM ingest_keys) THEN
        RAISE EXCEPTION 'project purge left live rows';
    END IF;
    IF NOT EXISTS (
        SELECT FROM audit_log AS receipt
        JOIN audit_log AS origin ON receipt.previous_hash = origin.hash
        WHERE receipt.project_id = 1 AND receipt.action = 'delete.complete' AND origin.action = 'create'
    ) THEN
        RAISE EXCEPTION 'project purge broke the historical audit chain';
    END IF;
END;
$$;

SET LOCAL ROLE bind_test_worker;
DO $$
DECLARE
    failed_constraint text;
BEGIN
    IF has_table_privilege('audit_log', 'UPDATE')
       OR has_table_privilege('audit_log', 'DELETE')
       OR has_table_privilege('audit_log', 'TRUNCATE') THEN
        RAISE EXCEPTION 'worker audit log grants allow mutation';
    END IF;
    BEGIN
        DELETE FROM organizations WHERE slug = 'one';
        RAISE EXCEPTION 'worker organization deletion erased audit receipts';
    -- PostgreSQL 18 reports RESTRICT as SQLSTATE 23001; older versions
    -- report the same constraint as foreign_key_violation (23503).
    EXCEPTION WHEN foreign_key_violation OR SQLSTATE '23001' THEN
        GET STACKED DIAGNOSTICS failed_constraint = CONSTRAINT_NAME;
        IF failed_constraint IS DISTINCT FROM 'audit_log_org_id_fkey' THEN
            RAISE;
        END IF;
    END;
    IF (SELECT count(*) FROM organizations) <> 1 OR (SELECT count(*) FROM audit_log) <> 2 THEN
        RAISE EXCEPTION 'denied worker deletion lost audit receipts';
    END IF;
END;
$$;

SET LOCAL ROLE bind_test_api;
SET LOCAL bind.org_id = '00000000-0000-0000-0000-000000000000';
INSERT INTO audit_log (actor_type, action, target_type) VALUES ('system', 'login.failed', 'login');
DO $$
BEGIN
    IF (SELECT array_agg(action) FROM audit_log) IS DISTINCT FROM ARRAY['login.failed'] THEN
        RAISE EXCEPTION 'wrong platform audit rows visible';
    END IF;
END;
$$;
SET LOCAL bind.org_id = '';
DO $$
BEGIN
    IF EXISTS (SELECT FROM audit_log) THEN
        RAISE EXCEPTION 'unscoped read returned platform audit rows';
    END IF;
END;
$$;

RESET ROLE;
DELETE FROM users WHERE id = '00000000-0000-0000-0000-000000000003';
DO $$
BEGIN
    IF EXISTS (SELECT FROM sessions) OR EXISTS (SELECT FROM memberships) THEN
        RAISE EXCEPTION 'user deletion left dependent rows';
    END IF;
    IF (SELECT count(*) FROM audit_log WHERE org_id = '00000000-0000-0000-0000-000000000001') <> 2 THEN
        RAISE EXCEPTION 'user deletion lost organization audit history';
    END IF;
END;
$$;
