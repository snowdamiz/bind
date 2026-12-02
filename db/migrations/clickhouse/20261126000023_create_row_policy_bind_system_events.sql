-- Migration: 20261126000023_create_row_policy_bind_system_events.sql
-- Plan §6 & §9 Layer 3: Explicit permissive row policy on `events` for system roles.

CREATE ROW POLICY IF NOT EXISTS bind_system_events ON events
    FOR SELECT
    USING 1
    AS PERMISSIVE
    TO bind_admin_role, bind_load_role;
