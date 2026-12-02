-- Migration: 20261126000015_create_bind_admin_role.sql
-- Plan §6: Admin role for migrations and disaster recovery runbooks.

CREATE ROLE IF NOT EXISTS bind_admin_role;
