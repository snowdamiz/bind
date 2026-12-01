-- Migration: 20261126000017_grant_bind_load_role.sql
-- Plan §6: Loader ingest and rec_seq recovery grants on `logs` and `events`.
-- Uses runner database context.

GRANT
    INSERT ON logs,
    SELECT ON logs,
    INSERT ON events,
    SELECT ON events
TO bind_load_role;
