-- SENTINEL — Migration 000014: Routing Graph
-- Added: surface_tag, max_speed_kmh, bridge, name.

CREATE TABLE routing_edges (
    id                      bigserial           PRIMARY KEY,
    osm_id                  bigint,
    source                  integer,
    target                  integer,
    geom                    geometry(LineString, 4326) NOT NULL,
    length_m                double precision    NOT NULL,
    cost                    double precision    NOT NULL,
    reverse_cost            double precision    NOT NULL,
    -- Road attributes from OSM
    highway_tag             text,
    name                    text,               -- Road name for commander reference
    surface_tag             text,               -- paved, unpaved, gravel, dirt
    max_speed_kmh           smallint,           -- From OSM maxspeed tag
    bridge                  boolean             NOT NULL DEFAULT false,
    oneway                  boolean             NOT NULL DEFAULT false,
    -- Terrain cost modifiers (updated by load_srtm.sh)
    elevation_gain_m        double precision    DEFAULT 0.0,
    max_gradient_pct        double precision    DEFAULT 0.0,
    -- Threat modifiers (updated by invalidation worker)
    threat_cost_modifier    double precision    NOT NULL DEFAULT 1.0,
    threat_dirty            boolean             NOT NULL DEFAULT false
);

CREATE INDEX routing_edges_geom_idx   ON routing_edges USING GIST (geom);
CREATE INDEX routing_edges_source_idx ON routing_edges (source);
CREATE INDEX routing_edges_target_idx ON routing_edges (target);
CREATE INDEX routing_edges_dirty_idx  ON routing_edges (threat_dirty) WHERE threat_dirty = true;

GRANT SELECT ON routing_edges TO sentinel_api, sentinel_joc, sentinel_worker;
GRANT UPDATE ON routing_edges TO sentinel_worker;
