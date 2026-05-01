-- SENTINEL — Migration 000006: Geofences
-- Operational zones — FOBs, exclusion zones, patrol boundaries, no-go areas.

CREATE TYPE geofence_type AS ENUM (
    'exclusion',        -- Assets must not enter (triggers breach on entry)
    'inclusion',        -- Assets must not exit (triggers breach on exit)
    'observation',      -- Monitoring only — no breach alert
    'forward_ob',       -- Forward operating base perimeter
    'no_fly'            -- No-fly zone (applies to aircraft assets)
);

CREATE TABLE geofences (
    id              uuid                    PRIMARY KEY DEFAULT uuid_generate_v4(),
    tenant_id       uuid                    NOT NULL REFERENCES tenants(id),
    name            text                    NOT NULL,
    zone_type       geofence_type           NOT NULL,
    boundary        geometry(Polygon, 4326) NOT NULL,  -- WGS84 polygon
    classification  classification_level    NOT NULL DEFAULT 'UNCLASSIFIED',
    is_active       boolean                 NOT NULL DEFAULT true,
    created_by      uuid,   -- user_id — not a FK to avoid circular dependency
    created_at      timestamptz             NOT NULL DEFAULT now(),
    valid_from      timestamptz,            -- NULL = active immediately
    valid_until     timestamptz,            -- NULL = no expiry
    metadata        jsonb                   NOT NULL DEFAULT '{}'
);

CREATE INDEX geofences_tenant_idx      ON geofences (tenant_id);
CREATE INDEX geofences_boundary_idx    ON geofences USING GIST (boundary);
CREATE INDEX geofences_active_idx      ON geofences (tenant_id, is_active)
    WHERE is_active = true;

ALTER TABLE geofences ENABLE ROW LEVEL SECURITY;

CREATE POLICY geofences_tenant_isolation ON geofences
    AS RESTRICTIVE
    USING (tenant_id = current_tenant_id());

GRANT SELECT, INSERT, UPDATE ON geofences TO sentinel_api;
GRANT SELECT ON geofences TO sentinel_joc, sentinel_worker, sentinel_daemon;

COMMENT ON TABLE geofences IS
    'Operational zones defined as WGS84 polygons. '
    'The C geofence engine (.so) tests asset positions against active geofences. '
    'Breach detection reads from this table via sentinel_daemon role.';

COMMENT ON COLUMN geofences.boundary IS
    'Closed polygon ring in WGS84 (SRID 4326). '
    'First and last vertices are identical (WKT/PostGIS convention). '
    'The C geofence engine receives vertices as an array of lon/lat pairs.';
