-- SENTINEL — Migration 000003: RLS Bootstrap
-- Establishes the tenant context mechanism used by all subsequent RLS policies.
-- This migration must run before any tenant-scoped table is created.

-- ---------------------------------------------------------------------------
-- Tenant context function
-- ---------------------------------------------------------------------------
-- Returns the UUID of the current tenant from the session variable set by
-- the application via: SET LOCAL app.current_tenant = '<uuid>'
--
-- Returns NULL if the variable is unset. RLS policies use:
--   tenant_id = current_tenant_id()
-- A NULL result causes the equality to evaluate to NULL (not TRUE),
-- so the row is not returned. The policy fails CLOSED — no context = no data.
--
-- SECURITY DEFINER is used so the function executes with the permissions of
-- the defining role regardless of the calling role. This prevents privilege
-- escalation via function replacement.

CREATE OR REPLACE FUNCTION current_tenant_id() RETURNS uuid AS $$
    SELECT NULLIF(current_setting('app.current_tenant', true), '')::uuid;
$$ LANGUAGE sql STABLE SECURITY DEFINER;

COMMENT ON FUNCTION current_tenant_id() IS
    'Returns the tenant UUID from the session variable app.current_tenant. '
    'Returns NULL if unset. Used in all RLS policies. '
    'app.current_tenant is set via SET LOCAL at the start of every transaction '
    'by api/sentinel/db/connection.py — see docs/architecture/rls_contract.md.';


-- ---------------------------------------------------------------------------
-- Current user function (for audit logging)
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION current_sentinel_user_id() RETURNS uuid AS $$
    SELECT NULLIF(current_setting('app.current_user_id', true), '')::uuid;
$$ LANGUAGE sql STABLE SECURITY DEFINER;


-- ---------------------------------------------------------------------------
-- PostgreSQL roles
-- ---------------------------------------------------------------------------
-- These roles are referenced by subsequent migrations.
-- Passwords are set via environment variables at deployment time —
-- not hardcoded here.

DO $$
BEGIN
    -- Application API role — executes under RLS
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'sentinel_api') THEN
        CREATE ROLE sentinel_api LOGIN;
    END IF;

    -- C daemon role — BYPASSRLS for high-throughput INSERT to asset_positions
    -- Has no SELECT privilege — write-only to the positions table
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'sentinel_daemon') THEN
        CREATE ROLE sentinel_daemon LOGIN BYPASSRLS;
    END IF;

    -- Procrastinate worker role — BYPASSRLS for cross-tenant tasks
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'sentinel_worker') THEN
        CREATE ROLE sentinel_worker LOGIN BYPASSRLS;
    END IF;

    -- Joint Operations Commander role — cross-tenant SELECT, no write
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'sentinel_joc') THEN
        CREATE ROLE sentinel_joc LOGIN;
    END IF;

    -- Migration role — superuser equivalent, only used for schema management
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'sentinel_migration') THEN
        CREATE ROLE sentinel_migration LOGIN SUPERUSER;
    END IF;
END;
$$;

-- Grant schema usage
GRANT USAGE ON SCHEMA public TO sentinel_api, sentinel_daemon, sentinel_worker, sentinel_joc;
