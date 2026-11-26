-- Migration: 20261126223002_create_bind_dash_long_range_role.sql
-- Plan §6, §7 & §9 Layer 3: Long-range (>60d cold volume) dashboard query role bound to
-- `bind_dash_long_range_profile` (15s CONST execution limit; 500M rows read; 10k result rows).

CREATE ROLE IF NOT EXISTS bind_dash_long_range_role SETTINGS PROFILE 'bind_dash_long_range_profile';
