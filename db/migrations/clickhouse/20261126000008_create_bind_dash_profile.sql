-- Migration: 20261126000008_create_bind_dash_profile.sql
-- Plan §6, §7 & §9 Layer 3: Dashboard query settings profile (5s hard stop).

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
