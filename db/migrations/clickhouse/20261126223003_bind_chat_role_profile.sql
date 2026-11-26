-- Migration: 20261126223003_bind_chat_role_profile.sql
-- Plan §6 & §9 Layer 3: Replay-safe binding of `bind_chat_profile` to `bind_chat_role`
-- so environments where the role was pre-created before `20261126000011` still enforce
-- the authoritative CONST resource limits.

ALTER ROLE bind_chat_role SETTINGS PROFILE 'bind_chat_profile';
