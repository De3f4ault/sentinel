-- SENTINEL PostgreSQL Init Script
-- infra/docker/postgres/init.sql
--
-- Runs once when the postgres container starts for the first time
-- (only if the data volume is empty — not on every restart).
--
-- The postgres container has already created the sentinel_migration superuser
-- via POSTGRES_USER / POSTGRES_PASSWORD. This script:
--   1. Updates sentinel_migration's password to match SENTINEL_MIGRATION_PASSWORD
--      in .env (the compose env var POSTGRES_PASSWORD is the bootstrap password only)
--   2. Creates all remaining application roles
--   3. Sets database-level GUC defaults for RLS
--
-- Role separation:
--   sentinel_migration  — Superuser. Runs golang-migrate. Never used by app code.
--   sentinel_api        — App role. Connects through PgBouncer (transaction mode).
--   sentinel_worker     — BYPASSRLS. Direct connection for NOTIFY listener + Procrastinate.
--   sentinel_joc        — Read-only cross-tenant. Granted by migration 000021.
--   sentinel_daemon     — C GPS daemon. Writes asset_positions directly via libpq.

-- sentinel_migration already exists (created by POSTGRES_USER env var).
-- Update its password to the value that all scripts expect.
ALTER ROLE sentinel_migration WITH PASSWORD 'sentinel_dev_migration';

-- sentinel_api
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'sentinel_api') THEN
        CREATE ROLE sentinel_api LOGIN PASSWORD 'sentinel_dev_api';
    END IF;
END;
$$;

-- sentinel_worker — BYPASSRLS for cross-tenant NOTIFY drain
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'sentinel_worker') THEN
        CREATE ROLE sentinel_worker LOGIN BYPASSRLS PASSWORD 'sentinel_dev_worker';
    END IF;
END;
$$;

-- sentinel_joc — read-only cross-tenant (JOC role)
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'sentinel_joc') THEN
        CREATE ROLE sentinel_joc LOGIN PASSWORD 'sentinel_dev_joc';
    END IF;
END;
$$;

-- sentinel_daemon — C GPS daemon writes asset_positions via libpq
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'sentinel_daemon') THEN
        CREATE ROLE sentinel_daemon LOGIN PASSWORD 'sentinel_dev_daemon';
    END IF;
END;
$$;

-- Database-level GUC defaults for RLS session variables.
-- Prevents current_setting('app.current_tenant', true) from throwing
-- on a fresh connection before SET LOCAL has been called.
ALTER DATABASE sentinel SET app.current_tenant = '';
ALTER DATABASE sentinel SET app.current_user_id = '';
