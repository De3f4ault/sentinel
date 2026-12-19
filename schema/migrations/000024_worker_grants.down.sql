-- SENTINEL — Migration 000024 DOWN: Revoke Procrastinate Worker Grants
--
-- Reverts the blanket grants given to sentinel_worker in the UP migration.
-- After rollback, sentinel_worker retains only the explicit grants from
-- 000023 (SELECT, UPDATE on breach_events) which are reverted by 000023 DOWN.

REVOKE ALL ON ALL TABLES    IN SCHEMA public FROM sentinel_worker;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA public FROM sentinel_worker;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA public FROM sentinel_worker;

-- Revoke the default privilege rules so future objects are not auto-granted.
ALTER DEFAULT PRIVILEGES FOR ROLE sentinel_migration IN SCHEMA public
    REVOKE ALL ON TABLES    FROM sentinel_worker;
ALTER DEFAULT PRIVILEGES FOR ROLE sentinel_migration IN SCHEMA public
    REVOKE ALL ON SEQUENCES FROM sentinel_worker;
ALTER DEFAULT PRIVILEGES FOR ROLE sentinel_migration IN SCHEMA public
    REVOKE EXECUTE ON FUNCTIONS FROM sentinel_worker;

-- Restore the explicit grants from 000023 that this migration implicitly
-- superseded, so a partial rollback (only 000024) leaves the DB consistent.
GRANT SELECT, UPDATE ON breach_events TO sentinel_worker;
