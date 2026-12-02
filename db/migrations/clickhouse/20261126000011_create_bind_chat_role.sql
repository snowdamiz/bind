-- Migration: 20261126000011_create_bind_chat_role.sql
-- Plan §6 & §9 Layer 3: Chat query role bound to `bind_chat_profile`.

CREATE ROLE IF NOT EXISTS bind_chat_role SETTINGS PROFILE 'bind_chat_profile';
