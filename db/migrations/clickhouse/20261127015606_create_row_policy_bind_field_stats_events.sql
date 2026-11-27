-- Migration: 20261127015606_create_row_policy_bind_field_stats_events.sql
-- Plan §8 & §9 Layer 3: Dedicated restrictive tenant row policy on `events` for
-- `bind_field_stats_role`, isolated from existing dashboard/chat/backfill and
-- system row policies. Uses `accurateCast(getSetting('SQL_bind_project'), 'UInt32')
-- AND project_id > 0` to reject missing, negative, non-numeric, zero, or UInt32
-- overflow values.

CREATE ROW POLICY IF NOT EXISTS bind_field_stats_events ON events
    FOR SELECT
    USING project_id = accurateCast(getSetting('SQL_bind_project'), 'UInt32') AND project_id > 0
    AS RESTRICTIVE
    TO bind_field_stats_role;
