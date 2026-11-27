-- Standalone psql entrypoint after the call-site index migration.
-- The production migration is also the fixture's schema source.
\ir ../../../db/migrations/postgres/20261127170600_index_blob_cache.up.sql
