-- SENTINEL — Migration 000011: Routing Graph
-- OSM road/track network for pgRouting terrain-aware route planning.
-- This table is populated by the load_osm.sh script using osm2pgrouting.

-- ---------------------------------------------------------------------------
-- Routing edges table (pgRouting format)
-- ---------------------------------------------------------------------------

CREATE TABLE routing_edges (
    id              bigserial           PRIMARY KEY,
    osm_id          bigint,             -- Original OSM way ID
    source          integer,            -- pgRouting source node
    target          integer,            -- pgRouting target node
    geom            geometry(LineString, 4326) NOT NULL,
    length_m        double precision    NOT NULL,   -- Actual length in metres
    -- Base costs (set by osm2pgrouting from OSM tags)
    cost            double precision    NOT NULL,   -- Forward traversal cost
    reverse_cost    double precision    NOT NULL,   -- Reverse traversal cost
    -- Terrain cost modifiers (updated by load_srtm.sh)
    elevation_gain_m    double precision DEFAULT 0.0,  -- Net elevation change
    max_gradient_pct    double precision DEFAULT 0.0,  -- Steepest gradient on edge
    -- Threat modifiers (updated by invalidation worker)
    threat_cost_modifier double precision NOT NULL DEFAULT 1.0,  -- Multiplier
    threat_dirty         boolean         NOT NULL DEFAULT false,  -- Needs recalculation
    -- Road class from OSM
    highway_tag     text,               -- motorway, primary, secondary, track, path...
    -- Access
    oneway          boolean             NOT NULL DEFAULT false
);

CREATE INDEX routing_edges_geom_idx     ON routing_edges USING GIST (geom);
CREATE INDEX routing_edges_source_idx   ON routing_edges (source);
CREATE INDEX routing_edges_target_idx   ON routing_edges (target);
CREATE INDEX routing_edges_dirty_idx    ON routing_edges (threat_dirty)
    WHERE threat_dirty = true;

-- pgRouting topology nodes (created by pgr_createTopology)
-- Created by load_osm.sh — not defined here to allow osm2pgrouting to manage it

GRANT SELECT ON routing_edges TO sentinel_api, sentinel_joc, sentinel_worker;
GRANT UPDATE ON routing_edges TO sentinel_worker;  -- Worker updates threat modifiers

COMMENT ON TABLE routing_edges IS
    'OSM road and track network prepared for pgRouting. '
    'Populated by schema/scripts/load_osm.sh using osm2pgrouting. '
    'Elevation data merged by load_srtm.sh (max_gradient_pct, elevation_gain_m). '
    'threat_cost_modifier is updated by the route invalidation Procrastinate worker '
    'when new threat data is imported. threat_dirty flags edges needing recalculation.';

COMMENT ON COLUMN routing_edges.threat_cost_modifier IS
    'Multiplier applied to base cost when routing through areas near threat events. '
    '1.0 = no threat effect. >1.0 = penalised. Very high values effectively block the edge. '
    'Updated by workers/sentinel_workers/tasks/route_invalidation.py.';
