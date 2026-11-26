-- Migration: 20261126223006_grant_long_range_read_roles.sql
-- Plan §6, §7 & §9 Layer 3: Least-privilege SELECT-only grants for long-range chat and
-- dashboard roles (identical to `20261126000016`: no BACKUP, no system.*, no DDL,
-- no administrative powers). Uses runner database context.

GRANT
    SELECT ON logs,
    SELECT ON events,
    SELECT ON template_counts_1m,
    SELECT ON event_counts_1m
TO bind_chat_long_range_role, bind_dash_long_range_role;
