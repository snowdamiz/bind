-- Migration: 20261126000010_create_bind_backfill_profile.sql
-- Plan §6: Worker backfill/deletion settings profile.

CREATE SETTINGS PROFILE IF NOT EXISTS bind_backfill_profile
SETTINGS
    readonly = 0,
    serialize_query_plan = 0 CONST;
