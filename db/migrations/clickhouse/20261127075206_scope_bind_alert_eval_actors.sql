CREATE ROW POLICY IF NOT EXISTS bind_alert_eval_actors ON event_counts_1m
    FOR SELECT
    USING project_id = accurateCast(getSetting('SQL_bind_project'), 'UInt32') AND project_id > 0
    AS RESTRICTIVE
    TO bind_alert_eval_role;
