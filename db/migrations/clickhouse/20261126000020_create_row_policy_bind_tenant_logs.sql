-- Migration: 20261126000020_create_row_policy_bind_tenant_logs.sql
-- Plan §6 & §9 Layer 3: Restrictive tenant row policy on `logs`.
-- Uses `accurateCast(getSetting('SQL_bind_project'), 'UInt32') AND project_id > 0`
-- to reject negative, non-numeric, zero, or > 4294967295 (UInt32 wrap-around) values.

CREATE ROW POLICY IF NOT EXISTS bind_tenant_logs ON logs
    FOR SELECT
    USING project_id = accurateCast(getSetting('SQL_bind_project'), 'UInt32') AND project_id > 0
    AS RESTRICTIVE
    TO bind_chat_role, bind_dash_role, bind_backfill_role;
