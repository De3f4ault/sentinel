-- SENTINEL — Migration 000003: RLS Bootstrap
-- Tenant context functions and PostgreSQL roles.

CREATE OR REPLACE FUNCTION current_tenant_id() RETURNS uuid AS $$
    SELECT NULLIF(current_setting('app.current_tenant', true), '')::uuid;
$$ LANGUAGE sql STABLE SECURITY DEFINER;

CREATE OR REPLACE FUNCTION current_sentinel_user_id() RETURNS uuid AS $$
    SELECT NULLIF(current_setting('app.current_user_id', true), '')::uuid;
$$ LANGUAGE sql STABLE SECURITY DEFINER;

-- Roles
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'sentinel_api') THEN
        CREATE ROLE sentinel_api LOGIN;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'sentinel_daemon') THEN
        CREATE ROLE sentinel_daemon LOGIN BYPASSRLS;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'sentinel_worker') THEN
        CREATE ROLE sentinel_worker LOGIN BYPASSRLS;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'sentinel_joc') THEN
        CREATE ROLE sentinel_joc LOGIN;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'sentinel_migration') THEN
        CREATE ROLE sentinel_migration LOGIN SUPERUSER;
    END IF;
END;
$$;

GRANT USAGE ON SCHEMA public TO sentinel_api, sentinel_daemon, sentinel_worker, sentinel_joc;
