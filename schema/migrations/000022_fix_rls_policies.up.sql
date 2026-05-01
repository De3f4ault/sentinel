-- SENTINEL — Migration 000022: Fix RLS Policies
-- BUG: All previous policies were AS RESTRICTIVE with no AS PERMISSIVE companion.
-- PostgreSQL requires at least one permissive policy to return rows.
-- With only restrictive policies, ALL tables return 0 rows regardless of tenant.
--
-- DESIGN:
--   sentinel_api  → PERMISSIVE, filtered by current_tenant_id()
--   sentinel_joc  → PERMISSIVE, USING(true) — sees all tenants directly
--   sentinel_daemon/worker have BYPASSRLS — no policy needed

-- ---------------------------------------------------------------------------
-- assets
-- ---------------------------------------------------------------------------
DROP POLICY IF EXISTS assets_tenant_isolation ON assets;

CREATE POLICY assets_api_access ON assets
    AS PERMISSIVE TO sentinel_api
    USING (tenant_id = current_tenant_id());

CREATE POLICY assets_joc_access ON assets
    AS PERMISSIVE TO sentinel_joc
    USING (true);

-- ---------------------------------------------------------------------------
-- asset_positions
-- ---------------------------------------------------------------------------
DROP POLICY IF EXISTS asset_positions_tenant_isolation ON asset_positions;

CREATE POLICY asset_positions_api_access ON asset_positions
    AS PERMISSIVE TO sentinel_api
    USING (tenant_id = current_tenant_id());

CREATE POLICY asset_positions_joc_access ON asset_positions
    AS PERMISSIVE TO sentinel_joc
    USING (true);

-- ---------------------------------------------------------------------------
-- users
-- ---------------------------------------------------------------------------
DROP POLICY IF EXISTS users_tenant_isolation ON users;

CREATE POLICY users_api_access ON users
    AS PERMISSIVE TO sentinel_api
    USING (tenant_id = current_tenant_id());

CREATE POLICY users_joc_access ON users
    AS PERMISSIVE TO sentinel_joc
    USING (true);

-- ---------------------------------------------------------------------------
-- geofences
-- ---------------------------------------------------------------------------
DROP POLICY IF EXISTS geofences_tenant_isolation ON geofences;

CREATE POLICY geofences_api_access ON geofences
    AS PERMISSIVE TO sentinel_api
    USING (tenant_id = current_tenant_id());

CREATE POLICY geofences_joc_access ON geofences
    AS PERMISSIVE TO sentinel_joc
    USING (true);

-- ---------------------------------------------------------------------------
-- operations
-- ---------------------------------------------------------------------------
DROP POLICY IF EXISTS operations_tenant_isolation ON operations;

CREATE POLICY operations_api_access ON operations
    AS PERMISSIVE TO sentinel_api
    USING (tenant_id = current_tenant_id());

CREATE POLICY operations_joc_access ON operations
    AS PERMISSIVE TO sentinel_joc
    USING (true);

-- ---------------------------------------------------------------------------
-- operation_assets  (tenant derived from parent operation)
-- ---------------------------------------------------------------------------
DROP POLICY IF EXISTS operation_assets_tenant_isolation ON operation_assets;

CREATE POLICY operation_assets_api_access ON operation_assets
    AS PERMISSIVE TO sentinel_api
    USING (
        EXISTS (
            SELECT 1 FROM operations
            WHERE operations.id = operation_assets.operation_id
              AND operations.tenant_id = current_tenant_id()
        )
    );

CREATE POLICY operation_assets_joc_access ON operation_assets
    AS PERMISSIVE TO sentinel_joc
    USING (true);

-- ---------------------------------------------------------------------------
-- breach_events
-- ---------------------------------------------------------------------------
DROP POLICY IF EXISTS breach_events_tenant_isolation ON breach_events;

CREATE POLICY breach_events_api_access ON breach_events
    AS PERMISSIVE TO sentinel_api
    USING (tenant_id = current_tenant_id());

CREATE POLICY breach_events_joc_access ON breach_events
    AS PERMISSIVE TO sentinel_joc
    USING (true);

-- ---------------------------------------------------------------------------
-- active_routes
-- ---------------------------------------------------------------------------
DROP POLICY IF EXISTS active_routes_tenant_isolation ON active_routes;

CREATE POLICY active_routes_api_access ON active_routes
    AS PERMISSIVE TO sentinel_api
    USING (tenant_id = current_tenant_id());

CREATE POLICY active_routes_joc_access ON active_routes
    AS PERMISSIVE TO sentinel_joc
    USING (true);

-- ---------------------------------------------------------------------------
-- commander_decisions
-- ---------------------------------------------------------------------------
DROP POLICY IF EXISTS commander_decisions_tenant_isolation ON commander_decisions;

CREATE POLICY commander_decisions_api_access ON commander_decisions
    AS PERMISSIVE TO sentinel_api
    USING (tenant_id = current_tenant_id());

CREATE POLICY commander_decisions_joc_access ON commander_decisions
    AS PERMISSIVE TO sentinel_joc
    USING (true);
