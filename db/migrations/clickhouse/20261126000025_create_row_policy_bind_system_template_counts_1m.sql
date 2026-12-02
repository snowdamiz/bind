-- Migration: 20261126000025_create_row_policy_bind_system_template_counts_1m.sql
-- Plan §6 & §9 Layer 3: Explicit permissive row policy on `template_counts_1m` for system roles.

CREATE ROW POLICY IF NOT EXISTS bind_system_template_counts_1m ON template_counts_1m
    FOR SELECT
    USING 1
    AS PERMISSIVE
    TO bind_admin_role, bind_load_role;
