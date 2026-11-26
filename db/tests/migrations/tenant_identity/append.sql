SET LOCAL ROLE bind_test_api;
SET LOCAL bind.org_id = '00000000-0000-0000-0000-000000000002';
INSERT INTO audit_log (org_id, project_id, actor_type, action, target_type, metadata)
    SELECT '00000000-0000-0000-0000-000000000002', 2, 'system', 'test', 'project', to_jsonb(n)
    FROM generate_series(1, 16) AS n;
