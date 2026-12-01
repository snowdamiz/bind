-- The production migration reserves the policy but provisions no purge role.
-- Only this disposable fixture creates it and grants its minimal privileges.
CREATE ROLE bind_account_purge NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOBYPASSRLS;
GRANT SELECT, DELETE ON organizations, audit_log TO bind_account_purge;
DO $$
BEGIN
    IF pg_has_role('bind_test_api', 'bind_account_purge', 'MEMBER')
       OR pg_has_role('bind_test_worker', 'bind_account_purge', 'MEMBER') THEN
        RAISE EXCEPTION 'routine service can assume account purge authority';
    END IF;
END;
$$;

SET LOCAL ROLE bind_account_purge;
SET LOCAL bind.org_id = '';
DO $$
BEGIN
    IF has_table_privilege('audit_log', 'INSERT')
       OR has_table_privilege('audit_log', 'UPDATE')
       OR has_table_privilege('audit_log', 'TRUNCATE') THEN
        RAISE EXCEPTION 'account purge role has excess audit log privileges';
    END IF;
    DELETE FROM audit_log;
    IF FOUND THEN
        RAISE EXCEPTION 'unscoped account purge deleted audit history';
    END IF;
END;
$$;

SET LOCAL bind.org_id = '00000000-0000-0000-0000-000000000000';
DO $$
BEGIN
    DELETE FROM audit_log;
    IF FOUND THEN
        RAISE EXCEPTION 'account purge deleted platform audit history';
    END IF;
END;
$$;

-- The enclosing transaction models authorized account closure: purge the
-- complete chain, then the organization, without affecting another account.
SET LOCAL bind.org_id = '00000000-0000-0000-0000-000000000001';
DO $$
DECLARE
    deleted_rows bigint;
BEGIN
    DELETE FROM audit_log WHERE org_id = '00000000-0000-0000-0000-000000000002';
    IF FOUND THEN
        RAISE EXCEPTION 'account purge deleted another organization''s history';
    END IF;
    DELETE FROM audit_log WHERE org_id = '00000000-0000-0000-0000-000000000001';
    GET DIAGNOSTICS deleted_rows = ROW_COUNT;
    IF deleted_rows <> 2 THEN
        RAISE EXCEPTION 'account purge did not remove the complete audit chain';
    END IF;
    DELETE FROM organizations WHERE id = '00000000-0000-0000-0000-000000000001';
    IF NOT FOUND THEN
        RAISE EXCEPTION 'account purge did not remove the organization';
    END IF;
END;
$$;

RESET ROLE;
DO $$
BEGIN
    IF EXISTS (SELECT FROM organizations WHERE slug = 'one')
       OR EXISTS (SELECT FROM audit_log WHERE org_id = '00000000-0000-0000-0000-000000000001') THEN
        RAISE EXCEPTION 'account purge left organization history behind';
    END IF;
    IF (SELECT count(*) FROM organizations WHERE slug = 'two') <> 1
       OR (SELECT count(*) FROM projects WHERE id = 2) <> 1
       OR (SELECT count(*) FROM audit_log WHERE org_id = '00000000-0000-0000-0000-000000000002') <> 32
       OR (SELECT array_agg(action) FROM audit_log WHERE org_id IS NULL) IS DISTINCT FROM ARRAY['login.failed'] THEN
        RAISE EXCEPTION 'account purge damaged another account or platform history';
    END IF;
END;
$$;
