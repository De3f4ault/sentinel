-- SENTINEL — Migration 000021: JOC Grants and Coalition View
-- Updated for all new tables (users, operations, commander_decisions).
-- Uses denormalized last_position instead of LATERAL subquery.

GRANT SELECT ON users TO sentinel_joc;
GRANT SELECT ON operations TO sentinel_joc;
GRANT SELECT ON operation_assets TO sentinel_joc;
GRANT SELECT ON commander_decisions TO sentinel_joc;
GRANT SELECT ON elevation_rasters TO sentinel_joc;
GRANT SELECT ON admin_boundaries TO sentinel_joc;
GRANT SELECT ON threat_heatmaps TO sentinel_joc;

-- Coalition operational picture — uses denormalized fields on assets.
-- No more LATERAL subquery per asset.
CREATE OR REPLACE VIEW joc_active_assets AS
SELECT
    a.id,
    a.tenant_id,
    t.code              AS tenant_code,
    t.name              AS tenant_name,
    t.colour            AS tenant_colour,
    a.name              AS asset_name,
    a.callsign,
    a.asset_type,
    a.classification,
    a.last_position     AS position,
    a.last_speed_knots  AS speed_knots,
    a.last_heading_deg  AS heading_deg,
    a.last_seen_at      AS last_seen,
    (now() - a.last_seen_at) > interval '30 seconds' AS is_stale
FROM assets a
JOIN tenants t ON t.id = a.tenant_id
WHERE a.is_active = true
  AND t.is_active = true
  AND a.last_position IS NOT NULL;

GRANT SELECT ON joc_active_assets TO sentinel_joc;
