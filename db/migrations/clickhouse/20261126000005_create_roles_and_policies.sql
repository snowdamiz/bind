-- Migration: 20261126000005_create_roles_and_policies.sql
-- Plan §6 & §9 Layer 3: Multi-tenant settings profiles, roles, least-privilege grants,
-- custom-setting row policies, and per-project client_key quota.
--
-- Prerequisites in ClickHouse server config (`config.d/bind.xml`):
--   <custom_settings_prefixes>SQL_</custom_settings_prefixes>
--   <access_control_improvements>
--       <throw_on_unmatched_row_policies>true</throw_on_unmatched_row_policies>
--       <select_from_system_db_requires_grant>true</select_from_system_db_requires_grant>
--       <select_from_information_schema_requires_grant>true</select_from_information_schema_requires_grant>
--       <readonly_restricts_set_role>true</readonly_restricts_set_role>
--   </access_control_improvements>
--
-- Security note discovered in T0.3.8 on ClickHouse 26.3.72.6:
--   `toUInt32('4294967297')` silently wraps around to `1`! Using
--   `accurateCast(getSetting('SQL_bind_project'), 'UInt32')` rejects any negative,
--   non-numeric, or > 4294967295 (bigint overflow) value with CANNOT_PARSE_TEXT instead
--   of aliasing another tenant's project_id, and `project_id > 0` excludes 0.

CREATE SETTINGS PROFILE IF NOT EXISTS bind_chat_profile
SETTINGS
    readonly = 0,
    serialize_query_plan = 0 CONST,
    max_execution_time = 10 CONST,
    max_rows_to_read = 1000000000 CONST,
    max_result_rows = 5000 CONST,
    max_memory_usage = 2147483648 CONST,
    timeout_overflow_mode = 'throw' CONST,
    read_overflow_mode = 'throw' CONST,
    result_overflow_mode = 'throw' CONST;

CREATE SETTINGS PROFILE IF NOT EXISTS bind_chat_long_range_profile
SETTINGS
    readonly = 0,
    serialize_query_plan = 0 CONST,
    max_execution_time = 15 CONST,
    max_rows_to_read = 1000000000 CONST,
    max_result_rows = 5000 CONST,
    max_memory_usage = 2147483648 CONST,
    timeout_overflow_mode = 'throw' CONST,
    read_overflow_mode = 'throw' CONST,
    result_overflow_mode = 'throw' CONST;

CREATE SETTINGS PROFILE IF NOT EXISTS bind_dash_profile
SETTINGS
    readonly = 0,
    serialize_query_plan = 0 CONST,
    max_execution_time = 5 CONST,
    max_rows_to_read = 500000000 CONST,
    max_result_rows = 10000 CONST,
    max_memory_usage = 2147483648 CONST,
    timeout_overflow_mode = 'throw' CONST,
    read_overflow_mode = 'throw' CONST,
    result_overflow_mode = 'throw' CONST;

CREATE SETTINGS PROFILE IF NOT EXISTS bind_dash_long_range_profile
SETTINGS
    readonly = 0,
    serialize_query_plan = 0 CONST,
    max_execution_time = 15 CONST,
    max_rows_to_read = 500000000 CONST,
    max_result_rows = 10000 CONST,
    max_memory_usage = 2147483648 CONST,
    timeout_overflow_mode = 'throw' CONST,
    read_overflow_mode = 'throw' CONST,
    result_overflow_mode = 'throw' CONST;

CREATE SETTINGS PROFILE IF NOT EXISTS bind_backfill_profile
SETTINGS
    readonly = 0,
    serialize_query_plan = 0 CONST;

CREATE ROLE IF NOT EXISTS bind_chat_role SETTINGS PROFILE 'bind_chat_profile';
CREATE ROLE IF NOT EXISTS bind_dash_role SETTINGS PROFILE 'bind_dash_profile';
CREATE ROLE IF NOT EXISTS bind_load_role;
CREATE ROLE IF NOT EXISTS bind_backfill_role SETTINGS PROFILE 'bind_backfill_profile';
CREATE ROLE IF NOT EXISTS bind_admin_role;

-- Least-privilege table grants (§6 & §9): no BACKUP, no system.*, no table functions
GRANT SELECT ON bind.logs TO bind_chat_role, bind_dash_role;
GRANT SELECT ON bind.events TO bind_chat_role, bind_dash_role;
GRANT SELECT ON bind.template_counts_1m TO bind_chat_role, bind_dash_role;
GRANT SELECT ON bind.event_counts_1m TO bind_chat_role, bind_dash_role;

GRANT INSERT, SELECT ON bind.logs TO bind_load_role;
GRANT INSERT, SELECT ON bind.events TO bind_load_role;

GRANT SELECT, ALTER DELETE, ALTER UPDATE ON bind.logs TO bind_backfill_role;
GRANT SELECT, INSERT, ALTER DELETE, ALTER UPDATE ON bind.events TO bind_backfill_role;
GRANT SELECT ON bind.template_counts_1m TO bind_backfill_role;
GRANT SELECT, INSERT, ALTER DELETE ON bind.event_counts_1m TO bind_backfill_role;

GRANT ALL ON bind.* TO bind_admin_role;

-- Tenant row policies: one restrictive policy per multi-tenant table + explicit permissive
-- policy for system admin/loader roles (required when throw_on_unmatched_row_policies=true).
CREATE ROW POLICY IF NOT EXISTS bind_tenant_logs ON bind.logs
    FOR SELECT
    USING project_id = accurateCast(getSetting('SQL_bind_project'), 'UInt32') AND project_id > 0
    AS RESTRICTIVE
    TO bind_chat_role, bind_dash_role, bind_backfill_role;

CREATE ROW POLICY IF NOT EXISTS bind_system_logs ON bind.logs
    FOR SELECT
    USING 1
    AS PERMISSIVE
    TO bind_admin_role, bind_load_role, default;

CREATE ROW POLICY IF NOT EXISTS bind_tenant_events ON bind.events
    FOR SELECT
    USING project_id = accurateCast(getSetting('SQL_bind_project'), 'UInt32') AND project_id > 0
    AS RESTRICTIVE
    TO bind_chat_role, bind_dash_role, bind_backfill_role;

CREATE ROW POLICY IF NOT EXISTS bind_system_events ON bind.events
    FOR SELECT
    USING 1
    AS PERMISSIVE
    TO bind_admin_role, bind_load_role, default;

CREATE ROW POLICY IF NOT EXISTS bind_tenant_template_counts_1m ON bind.template_counts_1m
    FOR SELECT
    USING project_id = accurateCast(getSetting('SQL_bind_project'), 'UInt32') AND project_id > 0
    AS RESTRICTIVE
    TO bind_chat_role, bind_dash_role, bind_backfill_role;

CREATE ROW POLICY IF NOT EXISTS bind_system_template_counts_1m ON bind.template_counts_1m
    FOR SELECT
    USING 1
    AS PERMISSIVE
    TO bind_admin_role, bind_load_role, default;

CREATE ROW POLICY IF NOT EXISTS bind_tenant_event_counts_1m ON bind.event_counts_1m
    FOR SELECT
    USING project_id = accurateCast(getSetting('SQL_bind_project'), 'UInt32') AND project_id > 0
    AS RESTRICTIVE
    TO bind_chat_role, bind_dash_role, bind_backfill_role;

CREATE ROW POLICY IF NOT EXISTS bind_system_event_counts_1m ON bind.event_counts_1m
    FOR SELECT
    USING 1
    AS PERMISSIVE
    TO bind_admin_role, bind_load_role, default;

-- Per-project query quota keyed by client_key (§9 Layer 3)
CREATE QUOTA IF NOT EXISTS bind_project_quota
    KEYED BY client_key
    FOR INTERVAL 1 hour
        MAX queries = 2000,
        MAX read_rows = 100000000000,
        MAX execution_time = 1800
    TO bind_chat_role, bind_dash_role;
