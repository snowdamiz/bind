-- Migration: 20261126000027_create_row_policy_bind_system_event_counts_1m.sql
-- Plan §6 & §9 Layer 3: Explicit permissive row policy on `event_counts_1m` for system roles.

CREATE ROW POLICY IF NOT EXISTS bind_system_event_counts_1m ON event_counts_1m
    FOR SELECT
    USING 1
    AS PERMISSIVE
    TO bind_admin_role, bind_load_role;
