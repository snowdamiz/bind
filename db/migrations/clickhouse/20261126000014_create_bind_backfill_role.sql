-- Migration: 20261126000014_create_bind_backfill_role.sql
-- Plan §6: Worker backfill/deletion role bound to `bind_backfill_profile`.

CREATE ROLE IF NOT EXISTS bind_backfill_role SETTINGS PROFILE 'bind_backfill_profile';
