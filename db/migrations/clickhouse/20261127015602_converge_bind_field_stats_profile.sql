-- Migration: 20261127015602_converge_bind_field_stats_profile.sql
-- Plan §8 & §9 Layer 3: Replay-safe convergence of `bind_field_stats_profile` so
-- pre-existing environments still enforce the authoritative 50M-row CONST limits,
-- throw overflow modes, and `readonly = 0 MIN 0 MAX 1` constraint.

ALTER SETTINGS PROFILE bind_field_stats_profile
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
