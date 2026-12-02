-- Migration: 20261126000012_create_bind_dash_role.sql
-- Plan §6 & §9 Layer 3: Dashboard query role bound to `bind_dash_profile`.

CREATE ROLE IF NOT EXISTS bind_dash_role SETTINGS PROFILE 'bind_dash_profile';
