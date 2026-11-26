-- Migration: 20261126223005_bind_backfill_role_profile.sql
-- Plan §6: Replay-safe binding of `bind_backfill_profile` to `bind_backfill_role`
-- so environments where the role was pre-created before `20261126000014` still enforce
-- the authoritative settings profile.

ALTER ROLE bind_backfill_role SETTINGS PROFILE 'bind_backfill_profile';
