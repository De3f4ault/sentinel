-- SENTINEL — Migration 000008: Active Routes
-- Stores in-progress route plans for dynamic invalidation when threat picture changes.
-- When a threat batch import marks routing edges dirty, this table is joined to
-- find commanders with active routes through affected edges.

CREATE TYPE route_status AS ENUM (
    'planned',      -- Computed, not yet in use
    'active',       -- Asset currently following this route
    'completed',    -- Route was completed normally
    'invalidated',  -- Threat update made this route unsafe
    'aborted'       -- Commander cancelled
);

CREATE TABLE active_routes (
    id              uuid                    PRIMARY KEY DEFAULT uuid_generate_v4(),
    tenant_id       uuid                    NOT NULL REFERENCES tenants(id),
    asset_id        uuid                    NOT NULL REFERENCES assets(id),
    route_geometry  geometry(LineString, 4326) NOT NULL,  -- Full route path
    route_edges     integer[]               NOT NULL DEFAULT '{}',  -- pgRouting edge IDs
    origin          geometry(Point, 4326)   NOT NULL,
    destination     geometry(Point, 4326)   NOT NULL,
    cost_model      jsonb                   NOT NULL DEFAULT '{}',  -- Parameters used
    status          route_status            NOT NULL DEFAULT 'planned',
    computed_at     timestamptz             NOT NULL DEFAULT now(),
    activated_at    timestamptz,
    invalidated_at  timestamptz,
    invalidation_reason text
);

CREATE INDEX active_routes_tenant_idx     ON active_routes (tenant_id, status);
CREATE INDEX active_routes_asset_idx      ON active_routes (asset_id, status);
CREATE INDEX active_routes_geometry_idx   ON active_routes USING GIST (route_geometry);

-- Index on route_edges for fast intersection with dirty edge sets
CREATE INDEX active_routes_edges_idx ON active_routes USING GIN (route_edges);

ALTER TABLE active_routes ENABLE ROW LEVEL SECURITY;

CREATE POLICY active_routes_tenant_isolation ON active_routes
    AS RESTRICTIVE
    USING (tenant_id = current_tenant_id());

GRANT SELECT, INSERT, UPDATE ON active_routes TO sentinel_api;
GRANT SELECT, UPDATE ON active_routes TO sentinel_worker;  -- Worker invalidates routes
GRANT SELECT ON active_routes TO sentinel_joc;

COMMENT ON TABLE active_routes IS
    'In-progress route plans. When a threat batch import marks routing edges dirty, '
    'the Procrastinate worker queries: '
    '  SELECT ar.* FROM active_routes ar '
    '  WHERE ar.status = ''active'' '
    '  AND ar.route_edges && $dirty_edge_ids '
    'and pushes route_invalidated events to affected commanders. '
    'The route_edges GIN index makes this query fast.';

COMMENT ON COLUMN active_routes.route_edges IS
    'Array of pgRouting edge IDs this route traverses. '
    'Used for O(1) intersection test with dirty edge sets from threat imports. '
    'Populated from the pgr_dijkstra result at route computation time.';
