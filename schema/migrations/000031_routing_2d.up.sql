-- =============================================================================
-- Migration 000031 — pgRouting Extension + routing_graph Table
-- Phase 2D infrastructure foundation
--
-- Depends on: 000030 (operations 2C), planet_osm_line (OSM data loaded)
-- Run AFTER: docker compose up -d postgres (pgrouting/pgrouting:16-3.5-4.0)
-- Run BEFORE: make build-routing
--
-- Key design decisions (see docs/ops/theatre_setup.md for full rationale):
--   - routing_graph.geom stored in SRID 4326 (transformed from OSM SRID 3857)
--   - x1,y1,x2,y2 in geographic degrees for pgr_astar() heuristic
--   - access_cost_multiplier: permit roads preferred (0.7×), private penalised (2.5×)
--   - Algorithm: pgr_astar (not Dijkstra) — 1.28M edges requires heuristic guidance
-- =============================================================================

-- ---------------------------------------------------------------------------
-- Enable pgRouting extension
-- The pgrouting/pgrouting:16-3.5-4.0 image provides pgRouting 4.0.1
-- ---------------------------------------------------------------------------
CREATE EXTENSION IF NOT EXISTS pgrouting;

-- ---------------------------------------------------------------------------
-- routing_graph
-- Derived from planet_osm_line by make build-routing.
-- This table is rebuilt, not migrated — always safe to TRUNCATE + repopulate.
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS routing_graph (
    -- Core pgr_astar columns (required names and types)
    id              bigint          NOT NULL,   -- planet_osm_line.osm_id
    source          integer,                    -- populated by pgr_createTopology
    target          integer,                    -- populated by pgr_createTopology
    cost            float           NOT NULL DEFAULT 0,  -- km (forward)
    reverse_cost    float           NOT NULL DEFAULT 0,  -- km (backward), -1 = impassable

    -- Geometry (stored in 4326 — consistent with all other SENTINEL spatial data)
    geom            geometry(LineString, 4326),

    -- Road metadata
    road_class      text,           -- OSM highway value (track, primary, etc.)
    oneway          text,           -- original OSM oneway value ('yes'|'-1'|null)
    name            text,           -- OSM road name (for route display)

    -- A* heuristic columns (MUST be geographic degrees, computed at build time)
    x1              float,          -- ST_X(ST_Transform(ST_StartPoint(way), 4326))
    y1              float,          -- ST_Y(ST_Transform(ST_StartPoint(way), 4326))
    x2              float,          -- ST_X(ST_Transform(ST_EndPoint(way), 4326))
    y2              float,          -- ST_Y(ST_Transform(ST_EndPoint(way), 4326))

    -- Cost multipliers (computed at build time, not at query time)
    terrain_cost_multiplier float   NOT NULL DEFAULT 1.0,
    road_class_multiplier   float   NOT NULL DEFAULT 1.0,
    access_cost_multiplier  float   NOT NULL DEFAULT 1.0,

    CONSTRAINT routing_graph_pkey PRIMARY KEY (id)
);

-- GiST index on geometry for bbox filtering and nearest-node lookup
CREATE INDEX IF NOT EXISTS routing_graph_geom_idx
    ON routing_graph USING GIST (geom);

-- B-tree indexes for topology joins
CREATE INDEX IF NOT EXISTS routing_graph_source_idx ON routing_graph (source);
CREATE INDEX IF NOT EXISTS routing_graph_target_idx ON routing_graph (target);

-- ---------------------------------------------------------------------------
-- active_routes
-- Stores computed routes from POST /routes/calculate.
-- Routes are never hard-deleted — status tracks lifecycle.
-- ---------------------------------------------------------------------------
DO $$ BEGIN
    CREATE TYPE route_status AS ENUM ('active', 'invalidated', 'cancelled');
EXCEPTION WHEN duplicate_object THEN NULL;
END $$;

-- Add route_geometry and metadata columns if not already present
-- (active_routes table exists from earlier migration)
ALTER TABLE active_routes
    ADD COLUMN IF NOT EXISTS route_geometry  geometry(LineString, 4326),
    ADD COLUMN IF NOT EXISTS distance_km     float,
    ADD COLUMN IF NOT EXISTS estimated_time_hr float,
    ADD COLUMN IF NOT EXISTS threats_avoided integer DEFAULT 0,
    ADD COLUMN IF NOT EXISTS from_lng        float,
    ADD COLUMN IF NOT EXISTS from_lat        float,
    ADD COLUMN IF NOT EXISTS to_lng          float,
    ADD COLUMN IF NOT EXISTS to_lat          float,
    ADD COLUMN IF NOT EXISTS avoid_threats   boolean DEFAULT true,
    ADD COLUMN IF NOT EXISTS asset_type      text,
    ADD COLUMN IF NOT EXISTS status          text NOT NULL DEFAULT 'active',
    ADD COLUMN IF NOT EXISTS invalidated_at  timestamptz,
    ADD COLUMN IF NOT EXISTS calculated_at   timestamptz NOT NULL DEFAULT now();

-- Spatial index for route invalidation intersection check
CREATE INDEX IF NOT EXISTS active_routes_geom_idx
    ON active_routes USING GIST (route_geometry)
    WHERE status = 'active';

-- ---------------------------------------------------------------------------
-- threat_events — spatial index for route invalidation intersection check
-- Table already exists from earlier migrations. Real schema:
--   location        geometry(Point, 4326)  -- NOT 'position'
--   buffer_radius_m float                  -- NOT 'radius_m'
--   expires_at      timestamptz            -- NULL = active (no is_active column)
-- ---------------------------------------------------------------------------
CREATE INDEX IF NOT EXISTS threat_events_location_idx
    ON threat_events USING GIST (location);
    -- Note: unconditional index (no partial predicate) — now() is not IMMUTABLE.
    -- Filter WHERE expires_at IS NULL OR expires_at > now() at query time.

-- ---------------------------------------------------------------------------
-- route_channel NOTIFY trigger on threat_events
-- Fires on INSERT or UPDATE to threat position/radius/expiry.
-- ListenerChannel._handle_route_notify() intersects active routes
-- with the threat buffer and emits route_invalidated WS events.
--
-- Real column names (verified against actual schema 2026-05-16):
--   location        geometry(Point, 4326)  — NOT position
--   buffer_radius_m float                  — NOT radius_m
--   expires_at      timestamptz NULL       — NULL means never expires (active)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION notify_route_channel()
RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    payload json;
BEGIN
    payload := json_build_object(
        'threat_id',     NEW.id,
        'event_type',    NEW.event_type,
        'radius_m',      NEW.buffer_radius_m,
        'lng',           ST_X(NEW.location),
        'lat',           ST_Y(NEW.location),
        'expires_at',    NEW.expires_at
    );
    PERFORM pg_notify('route_channel', payload::text);
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_notify_route_channel ON threat_events;
CREATE TRIGGER trg_notify_route_channel
    AFTER INSERT OR UPDATE OF location, buffer_radius_m, expires_at
    ON threat_events
    FOR EACH ROW
    EXECUTE FUNCTION notify_route_channel();

-- ---------------------------------------------------------------------------
-- Verification query (run manually after make build-routing):
--
-- SELECT COUNT(*) FROM routing_graph WHERE source IS NOT NULL;
-- SELECT COUNT(*) FROM routing_graph_vertices_pgr;
-- SELECT pgr_version();
-- SELECT extname, extversion FROM pg_extension WHERE extname = 'pgrouting';
-- ---------------------------------------------------------------------------
