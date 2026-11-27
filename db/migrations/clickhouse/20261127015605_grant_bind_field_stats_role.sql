-- Migration: 20261127015605_grant_bind_field_stats_role.sql
-- Plan §8 & §9 Layer 3: Least-privilege SELECT-only grant on `events` for
-- `bind_field_stats_role` (no logs, no rollups, no writes, no DDL, no BACKUP,
-- no system.*, no table functions). Uses runner database context.

GRANT
    SELECT ON events
TO bind_field_stats_role;
