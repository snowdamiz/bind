-- Migration: 20261126000021_create_row_policy_bind_system_logs.sql
-- Plan §6 & §9 Layer 3: Explicit permissive row policy on `logs` for system roles
-- (required when `throw_on_unmatched_row_policies = true`; fails closed for all other roles/users).

CREATE ROW POLICY IF NOT EXISTS bind_system_logs ON logs
    FOR SELECT
    USING 1
    AS PERMISSIVE
    TO bind_admin_role, bind_load_role;
