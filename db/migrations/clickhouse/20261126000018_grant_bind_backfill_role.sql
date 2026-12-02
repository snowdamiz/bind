-- Migration: 20261126000018_grant_bind_backfill_role.sql
-- Plan §6: Worker backfill, deletion, and rollup rebuild grants.
-- Uses runner database context.

GRANT
    SELECT ON logs,
    ALTER DELETE ON logs,
    ALTER UPDATE ON logs,
    SELECT ON events,
    INSERT ON events,
    ALTER DELETE ON events,
    ALTER UPDATE ON events,
    SELECT ON template_counts_1m,
    SELECT ON event_counts_1m,
    INSERT ON event_counts_1m,
    ALTER DELETE ON event_counts_1m
TO bind_backfill_role;
