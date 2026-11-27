-- Migration: 20261127015607_converge_row_policy_bind_field_stats_events.sql
-- Plan §8 & §9 Layer 3: Replay-safe convergence of `bind_field_stats_events`
-- on `events` so pre-existing policies enforce the exact restrictive tenant
-- predicate solely for `bind_field_stats_role`.

ALTER ROW POLICY bind_field_stats_events ON events
    FOR SELECT
    USING project_id = accurateCast(getSetting('SQL_bind_project'), 'UInt32') AND project_id > 0
    AS RESTRICTIVE
    TO bind_field_stats_role;
