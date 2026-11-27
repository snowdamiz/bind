-- Migration: 20261127015604_bind_field_stats_role_profile.sql
-- Plan §8 & §9 Layer 3: Replay-safe binding of `bind_field_stats_profile` to
-- `bind_field_stats_role` so pre-existing environments still enforce the
-- authoritative 50M-row CONST resource limits.

ALTER ROLE bind_field_stats_role SETTINGS PROFILE 'bind_field_stats_profile';
