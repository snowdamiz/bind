-- Migration: 20261127015601_create_bind_field_stats_profile.sql
-- Plan §8 & §9 Layer 3: Field statistics query settings profile (T6.1).
-- `readonly = 0 MIN 0 MAX 1` allows HTTP request parameters to set `SQL_bind_project`
-- and `readonly = 1` while blocking `readonly = 2`; all scan, execution, result,
-- memory, query-plan, and throw overflow bounds are locked with `CONST` (50M rows cap).

CREATE SETTINGS PROFILE IF NOT EXISTS bind_field_stats_profile
SETTINGS
    readonly = 0 MIN 0 MAX 1,
    serialize_query_plan = 0 CONST,
    max_execution_time = 5 CONST,
    max_rows_to_read = 50000000 CONST,
    max_result_rows = 10000 CONST,
    max_memory_usage = 2147483648 CONST,
    timeout_overflow_mode = 'throw' CONST,
    read_overflow_mode = 'throw' CONST,
    result_overflow_mode = 'throw' CONST;
