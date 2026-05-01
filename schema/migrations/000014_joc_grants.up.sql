-- SENTINEL — Migration 000014: JOC Grants
-- Cross-tenant read access for the Joint Operations Commander role.
-- This migration must run AFTER all tenant-scoped tables are created.
--
-- The JOC role (sentinel_joc) can SELECT from all tenant-scoped tables
-- without RLS filtering. JOC has no INSERT, UPDATE, or DELETE on any table.
-- Write operations are rejected at the PostgreSQL privilege layer.
--
-- See docs/architecture/trust_chain.md — "The JOC Exception".

-- Assets — JOC sees all tenants' assets
GRANT SELECT ON assets TO sentinel_joc;

-- Asset positions — JOC sees all movement history
GRANT SELECT ON asset_positions TO sentinel_joc;

-- Geofences — JOC sees all operational zones
GRANT SELECT ON geofences TO sentinel_joc;

-- Breach events — JOC sees all breach history across tenants
GRANT SELECT ON breach_events TO sentinel_joc;

-- Active routes — JOC sees all in-progress routes (for deconfliction)
GRANT SELECT ON active_routes TO sentinel_joc;

-- Threat events — already granted to sentinel_api; JOC inherits via role
-- (Threat events have no tenant_id — already visible to all authenticated users)

-- Audit log — JOC can read the full audit trail
GRANT SELECT ON audit_log TO sentinel_joc;

-- Tenants table — JOC needs to read tenant metadata for coalition picture
GRANT SELECT ON tenants TO sentinel_joc;

-- ---------------------------------------------------------------------------
-- Deconfliction view
-- ---------------------------------------------------------------------------
-- Assembled coalition picture for JOC — all active assets across all tenants.
-- The RLS on assets does not apply when queried by sentinel_joc role.

CREATE OR REPLACE VIEW joc_active_assets AS
SELECT
    a.id,
    a.tenant_id,
    t.code        AS tenant_code,
    t.name        AS tenant_name,
    a.name        AS asset_name,
    a.callsign,
    a.asset_type,
    a.classification,
    -- Most recent position
    ap.position,
    ap.altitude_m,
    ap.speed_knots,
    ap.recorded_at AS last_seen,
    -- Staleness flag
    (now() - ap.recorded_at) > interval '30 seconds' AS is_stale
FROM assets a
JOIN tenants t ON t.id = a.tenant_id
LEFT JOIN LATERAL (
    SELECT position, altitude_m, speed_knots, recorded_at
    FROM asset_positions
    WHERE asset_id = a.id
    ORDER BY recorded_at DESC
    LIMIT 1
) ap ON true
WHERE a.is_active = true
  AND t.is_active = true;

GRANT SELECT ON joc_active_assets TO sentinel_joc;

COMMENT ON VIEW joc_active_assets IS
    'Coalition operational picture — all active assets across all tenants. '
    'Readable only by sentinel_joc role. '
    'Includes staleness indicator for positions older than 30 seconds. '
    'This view bypasses RLS because sentinel_joc role has direct GRANT SELECT. '
    'The RLS policies on assets are still active for sentinel_api queries.';
