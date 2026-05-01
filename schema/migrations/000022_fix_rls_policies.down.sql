-- Restore original (broken) restrictive-only policies — only needed for clean rollback
DROP POLICY IF EXISTS assets_api_access ON assets;
DROP POLICY IF EXISTS assets_joc_access ON assets;
CREATE POLICY assets_tenant_isolation ON assets AS RESTRICTIVE USING (tenant_id = current_tenant_id());

DROP POLICY IF EXISTS asset_positions_api_access ON asset_positions;
DROP POLICY IF EXISTS asset_positions_joc_access ON asset_positions;
CREATE POLICY asset_positions_tenant_isolation ON asset_positions AS RESTRICTIVE USING (tenant_id = current_tenant_id());

DROP POLICY IF EXISTS users_api_access ON users;
DROP POLICY IF EXISTS users_joc_access ON users;
CREATE POLICY users_tenant_isolation ON users AS RESTRICTIVE USING (tenant_id = current_tenant_id());

DROP POLICY IF EXISTS geofences_api_access ON geofences;
DROP POLICY IF EXISTS geofences_joc_access ON geofences;
CREATE POLICY geofences_tenant_isolation ON geofences AS RESTRICTIVE USING (tenant_id = current_tenant_id());

DROP POLICY IF EXISTS operations_api_access ON operations;
DROP POLICY IF EXISTS operations_joc_access ON operations;
CREATE POLICY operations_tenant_isolation ON operations AS RESTRICTIVE USING (tenant_id = current_tenant_id());

DROP POLICY IF EXISTS operation_assets_api_access ON operation_assets;
DROP POLICY IF EXISTS operation_assets_joc_access ON operation_assets;
CREATE POLICY operation_assets_tenant_isolation ON operation_assets AS RESTRICTIVE USING (EXISTS (SELECT 1 FROM operations WHERE operations.id = operation_assets.operation_id AND operations.tenant_id = current_tenant_id()));

DROP POLICY IF EXISTS breach_events_api_access ON breach_events;
DROP POLICY IF EXISTS breach_events_joc_access ON breach_events;
CREATE POLICY breach_events_tenant_isolation ON breach_events AS RESTRICTIVE USING (tenant_id = current_tenant_id());

DROP POLICY IF EXISTS active_routes_api_access ON active_routes;
DROP POLICY IF EXISTS active_routes_joc_access ON active_routes;
CREATE POLICY active_routes_tenant_isolation ON active_routes AS RESTRICTIVE USING (tenant_id = current_tenant_id());

DROP POLICY IF EXISTS commander_decisions_api_access ON commander_decisions;
DROP POLICY IF EXISTS commander_decisions_joc_access ON commander_decisions;
CREATE POLICY commander_decisions_tenant_isolation ON commander_decisions AS RESTRICTIVE USING (tenant_id = current_tenant_id());
