-- Migration: 20261126223004_bind_dash_role_profile.sql
-- Plan §6, §7 & §9 Layer 3: Replay-safe binding of `bind_dash_profile` to `bind_dash_role`
-- so environments where the role was pre-created before `20261126000012` still enforce
-- the authoritative CONST resource limits.

ALTER ROLE bind_dash_role SETTINGS PROFILE 'bind_dash_profile';
