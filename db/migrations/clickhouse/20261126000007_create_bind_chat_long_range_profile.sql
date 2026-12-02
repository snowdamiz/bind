-- Migration: 20261126000007_create_bind_chat_long_range_profile.sql
-- Plan §6 & §9 Layer 3: Chat long-range (>60d cold volume) settings profile (15s cap).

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
