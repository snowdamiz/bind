CREATE SETTINGS PROFILE IF NOT EXISTS bind_alert_eval_profile
SETTINGS
    readonly = 0 MIN 0 MAX 1,
    serialize_query_plan = 0 CONST,
    max_execution_time = 2 CONST,
    timeout_before_checking_execution_speed = 0 CONST,
    max_rows_to_read = 50000000 CONST,
    max_result_rows = 50 CONST,
    output_format_json_quote_64bit_integers = 1 CONST,
    max_memory_usage = 2147483648 CONST,
    timeout_overflow_mode = 'throw' CONST,
    read_overflow_mode = 'throw' CONST,
    result_overflow_mode = 'throw' CONST;
