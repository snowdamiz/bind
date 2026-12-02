-- Migration: 20261126000028_create_bind_project_quota.sql
-- Plan §9 Layer 3: Per-project query quota keyed by `client_key` (`quota_key = project_id`).

CREATE QUOTA IF NOT EXISTS bind_project_quota
    KEYED BY client_key
    FOR INTERVAL 1 hour
        MAX queries = 2000,
        MAX read_rows = 100000000000,
        MAX execution_time = 1800
    TO bind_chat_role, bind_dash_role;
