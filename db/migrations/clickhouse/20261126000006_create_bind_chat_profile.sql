-- Migration: 20261126000006_create_bind_chat_profile.sql
-- Plan §6 & §9 Layer 3: Chat query settings profile (`readonly = 0` so HTTP params set
-- `SQL_bind_project` and `readonly = 1`; resource limits locked with `CONST`).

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
