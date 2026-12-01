-- Migration: 20261126000026_create_row_policy_bind_tenant_event_counts_1m.sql
-- Plan §6 & §9 Layer 3: Restrictive tenant row policy on `event_counts_1m`.

CREATE ROW POLICY IF NOT EXISTS bind_tenant_event_counts_1m ON event_counts_1m
    FOR SELECT
    USING project_id = accurateCast(getSetting('SQL_bind_project'), 'UInt32') AND project_id > 0
    AS RESTRICTIVE
    TO bind_chat_role, bind_dash_role, bind_backfill_role;
