-- Migration: 20261127015603_create_bind_field_stats_role.sql
-- Plan §8 & §9 Layer 3: Dedicated field statistics role (T6.1) bound to
-- `bind_field_stats_profile` (50M max_rows_to_read CONST, strictly separate
-- from wider dashboard, chat, backfill, load, and system roles).

CREATE ROLE IF NOT EXISTS bind_field_stats_role SETTINGS PROFILE 'bind_field_stats_profile';
