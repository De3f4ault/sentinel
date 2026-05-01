-- SENTINEL — Migration 000008: Geofences
-- Added: altitude bounds for 3D geofencing, priority for overlap resolution,
-- applies_to for asset-type filtering, proper FK to users.

CREATE TABLE geofences (
    id                  uuid                    PRIMARY KEY DEFAULT uuid_generate_v4(),
    tenant_id           uuid                    NOT NULL REFERENCES tenants(id),
    name                text                    NOT NULL,
    zone_type           geofence_type           NOT NULL,
    boundary            geometry(Polygon, 4326) NOT NULL,
    -- 3D bounds — critical for no_fly zones
    altitude_floor_m    double precision,       -- NULL = ground level (0m)
    altitude_ceiling_m  double precision,       -- NULL = unlimited
    -- Overlap resolution
    priority            integer                 NOT NULL DEFAULT 0,  -- Higher = takes precedence
    -- Asset-type filtering
    applies_to          asset_type[]            NOT NULL DEFAULT '{}',  -- Empty = all types
    --
    classification      classification_level    NOT NULL DEFAULT 'UNCLASSIFIED',
    is_active           boolean                 NOT NULL DEFAULT true,
    created_by          uuid                    REFERENCES users(id),
    created_at          timestamptz             NOT NULL DEFAULT now(),
    updated_at          timestamptz             NOT NULL DEFAULT now(),
    valid_from          timestamptz,
    valid_until         timestamptz,
    metadata            jsonb                   NOT NULL DEFAULT '{}'
);

CREATE INDEX geofences_tenant_idx    ON geofences (tenant_id);
CREATE INDEX geofences_boundary_idx  ON geofences USING GIST (boundary);
CREATE INDEX geofences_active_idx    ON geofences (tenant_id, is_active) WHERE is_active = true;

ALTER TABLE geofences ENABLE ROW LEVEL SECURITY;

CREATE POLICY geofences_tenant_isolation ON geofences
    AS RESTRICTIVE
    USING (tenant_id = current_tenant_id());

GRANT SELECT, INSERT, UPDATE ON geofences TO sentinel_api;
GRANT SELECT ON geofences TO sentinel_joc, sentinel_worker, sentinel_daemon;

CREATE TRIGGER geofences_updated_at
    BEFORE UPDATE ON geofences
    FOR EACH ROW EXECUTE FUNCTION moddatetime(updated_at);

COMMENT ON COLUMN geofences.applies_to IS
    'Array of asset types this zone applies to. Empty array = all types. '
    'Example: a no_fly zone with applies_to = {uav, aircraft} will not '
    'trigger breach checks for ground vehicles. The C geofence engine '
    'filters by this field before testing spatial containment.';

COMMENT ON COLUMN geofences.altitude_floor_m IS
    'Lower altitude bound in metres ASL. NULL = ground level. '
    'A no_fly zone from 500m to 3000m only applies to assets reporting '
    'altitude between those bounds. Ground vehicles (altitude_m = NULL or 0) '
    'are not checked against this zone.';
