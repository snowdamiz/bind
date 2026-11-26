-- Migration: 20261126000016_grant_read_roles.sql
-- Plan §6 & §9 Layer 3: Least-privilege SELECT grants for chat and dashboard roles
-- (no BACKUP, no system.*, no table functions). Uses runner database context.

GRANT
    SELECT ON logs,
    SELECT ON events,
    SELECT ON template_counts_1m,
    SELECT ON event_counts_1m
TO bind_chat_role, bind_dash_role;
