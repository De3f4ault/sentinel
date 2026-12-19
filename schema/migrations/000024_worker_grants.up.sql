-- SENTINEL — Migration 000024: Procrastinate Worker Grants
--
-- Grants sentinel_worker full access to all procrastinate tables.
-- The procrastinate schema is installed by `procrastinate schema --apply`
-- (run by dev-full after migrations). This migration ensures that after
-- both steps complete, sentinel_worker can read/write procrastinate tables.
--
-- Why a separate migration (not in 000023)?
-- 000023 runs before procrastinate schema --apply creates the tables.
-- Grants on non-existent tables would fail. This migration is idempotent
-- and harmless if procrastinate tables don't exist yet (it grants on
-- current tables only). dev-full re-runs migrate-up after schema apply.

GRANT ALL ON ALL TABLES    IN SCHEMA public TO sentinel_worker;
GRANT ALL ON ALL SEQUENCES IN SCHEMA public TO sentinel_worker;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA public TO sentinel_worker;

-- Ensure future tables created by sentinel_migration are also accessible.
ALTER DEFAULT PRIVILEGES FOR ROLE sentinel_migration IN SCHEMA public
    GRANT ALL ON TABLES    TO sentinel_worker;
ALTER DEFAULT PRIVILEGES FOR ROLE sentinel_migration IN SCHEMA public
    GRANT ALL ON SEQUENCES TO sentinel_worker;
ALTER DEFAULT PRIVILEGES FOR ROLE sentinel_migration IN SCHEMA public
    GRANT EXECUTE ON FUNCTIONS TO sentinel_worker;
