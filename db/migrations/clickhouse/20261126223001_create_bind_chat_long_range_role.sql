-- Migration: 20261126223001_create_bind_chat_long_range_role.sql
-- Plan §6 & §9 Layer 3: Long-range (>60d cold volume) chat query role bound to
-- `bind_chat_long_range_profile` (15s CONST execution limit; distinct role/user
-- required because runtime profile switching is blocked by CONST/readonly=1 and
-- HTTP ?role= does not apply a non-default role's settings profile).

CREATE ROLE IF NOT EXISTS bind_chat_long_range_role SETTINGS PROFILE 'bind_chat_long_range_profile';
