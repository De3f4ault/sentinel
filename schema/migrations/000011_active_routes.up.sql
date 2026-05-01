-- SENTINEL — Migration 000011: Active Routes
-- Added: waypoints, estimated travel time, total distance, threat_zones_avoided,
-- requested_by, operation_id.

CREATE TABLE active_routes (
    id                      uuid                        PRIMARY KEY DEFAULT uuid_generate_v4(),
    tenant_id               uuid                        NOT NULL REFERENCES tenants(id),
    asset_id                uuid                        NOT NULL REFERENCES assets(id),
    operation_id            uuid                        REFERENCES operations(id),
    requested_by            uuid                        REFERENCES users(id),
    route_geometry          geometry(LineString, 4326)   NOT NULL,
    route_edges             integer[]                   NOT NULL DEFAULT '{}',
    origin                  geometry(Point, 4326)       NOT NULL,
    destination             geometry(Point, 4326)       NOT NULL,
    waypoints               geometry(MultiPoint, 4326),
    -- Computed metrics
    total_distance_m        double precision,
    estimated_travel_time_s integer,
    threat_zones_avoided    uuid[]                      NOT NULL DEFAULT '{}',
    --
    cost_model              jsonb                       NOT NULL DEFAULT '{}',
    status                  route_status                NOT NULL DEFAULT 'planned',
    computed_at             timestamptz                 NOT NULL DEFAULT now(),
    activated_at            timestamptz,
    invalidated_at          timestamptz,
    invalidation_reason     text
);

CREATE INDEX active_routes_tenant_idx   ON active_routes (tenant_id, status);
CREATE INDEX active_routes_asset_idx    ON active_routes (asset_id, status);
CREATE INDEX active_routes_geometry_idx ON active_routes USING GIST (route_geometry);
CREATE INDEX active_routes_edges_idx    ON active_routes USING GIN (route_edges);
CREATE INDEX active_routes_op_idx       ON active_routes (operation_id) WHERE operation_id IS NOT NULL;

ALTER TABLE active_routes ENABLE ROW LEVEL SECURITY;
CREATE POLICY active_routes_tenant_isolation ON active_routes AS RESTRICTIVE USING (tenant_id = current_tenant_id());

GRANT SELECT, INSERT, UPDATE ON active_routes TO sentinel_api;
GRANT SELECT, UPDATE ON active_routes TO sentinel_worker;
GRANT SELECT ON active_routes TO sentinel_joc;
