-- Migration: 20261126223009_extend_row_policy_bind_tenant_template_counts_1m.sql
-- Plan §6 & §9 Layer 3: Extend restrictive tenant row policy on `template_counts_1m`
-- to cover `bind_chat_long_range_role` and `bind_dash_long_range_role`.

ALTER ROW POLICY bind_tenant_template_counts_1m ON template_counts_1m
    FOR SELECT
    USING project_id = accurateCast(getSetting('SQL_bind_project'), 'UInt32') AND project_id > 0
    AS RESTRICTIVE
    TO bind_chat_role, bind_chat_long_range_role, bind_dash_role, bind_dash_long_range_role, bind_backfill_role;
