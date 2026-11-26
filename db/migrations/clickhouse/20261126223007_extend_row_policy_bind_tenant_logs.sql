-- Migration: 20261126223007_extend_row_policy_bind_tenant_logs.sql
-- Plan §6 & §9 Layer 3: Extend restrictive tenant row policy on `logs` to cover
-- `bind_chat_long_range_role` and `bind_dash_long_range_role` with the identical
-- `accurateCast(getSetting('SQL_bind_project'), 'UInt32') AND project_id > 0` predicate.

ALTER ROW POLICY bind_tenant_logs ON logs
    FOR SELECT
    USING project_id = accurateCast(getSetting('SQL_bind_project'), 'UInt32') AND project_id > 0
    AS RESTRICTIVE
    TO bind_chat_role, bind_chat_long_range_role, bind_dash_role, bind_dash_long_range_role, bind_backfill_role;
