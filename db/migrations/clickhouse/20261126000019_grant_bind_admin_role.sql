-- Migration: 20261126000019_grant_bind_admin_role.sql
-- Plan §6: Database-scoped admin grants for migrations and disaster recovery runbooks.
-- `ON *` scopes strictly to `currentDatabase().*` (runner database context), not `*.*`.

GRANT ALL ON * TO bind_admin_role;
