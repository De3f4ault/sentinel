-- =============================================================================
-- build_routing_graph.sql
-- Populates routing_graph from planet_osm_line (osm2pgsql default schema).
--
-- Called by: make build-routing
-- Depends on: migration 000031 applied, planet_osm_line populated
--
-- Runtime: 10-30 minutes on full HOA dataset (~1.28M included ways)
-- IDEMPOTENT: truncates before repopulating
--
-- Column reference (planet_osm_line, osm2pgsql default schema):
--   way         geometry  SRID 3857 (Web Mercator)
--   highway     text      road classification
--   osm_id      bigint    unique way identifier
--   oneway      text      'yes' | '-1' | NULL
--   access      text      'private' | 'no' | 'permit' | NULL | ...
--   name        text      road name
--
-- SRID strategy:
--   routing_graph.geom stored in 4326 (all SENTINEL spatial data is 4326)
--   cost = ST_Length(way)/1000.0  (metres in SRID 3857 ÷ 1000 = km)
--   A* heuristic columns (x1,y1,x2,y2) derived from 4326 geometry
-- =============================================================================

\echo '[build-routing] Truncating routing_graph...'
TRUNCATE routing_graph RESTART IDENTITY;

\echo '[build-routing] Inserting driveable ways from planet_osm_line...'

INSERT INTO routing_graph (
    id, cost, reverse_cost, geom,
    road_class, oneway, name,
    road_class_multiplier, access_cost_multiplier,
    x1, y1, x2, y2
)
SELECT
    osm_id                          AS id,

    -- Forward cost: km in SRID 3857 (ST_Length gives metres on projected CRS)
    -- oneway = '-1' means road is reverse-only: impassable forward
    CASE
        WHEN access = 'no'          THEN -1
        WHEN oneway = '-1'          THEN -1
        ELSE ST_Length(way) / 1000.0
    END                             AS cost,

    -- Reverse cost: impassable backward if oneway='yes', or access='no'
    CASE
        WHEN access = 'no'          THEN -1
        WHEN oneway = 'yes'         THEN -1
        ELSE ST_Length(way) / 1000.0
    END                             AS reverse_cost,

    -- Geometry in 4326 (canonical SENTINEL SRID)
    ST_Transform(way, 4326)         AS geom,

    highway                         AS road_class,
    oneway,
    name,

    -- Road class multiplier (lower = faster/preferred)
    CASE highway
        WHEN 'motorway'         THEN 0.70
        WHEN 'trunk'            THEN 0.75
        WHEN 'primary'          THEN 0.80
        WHEN 'secondary'        THEN 0.90
        WHEN 'tertiary'         THEN 1.00
        WHEN 'unclassified'     THEN 1.10
        WHEN 'residential'      THEN 1.20
        WHEN 'service'          THEN 1.40
        WHEN 'living_street'    THEN 1.50
        WHEN 'road'             THEN 1.30
        WHEN 'track'            THEN 1.80
        WHEN 'path'             THEN 3.00
        WHEN 'motorway_link'    THEN 0.75
        WHEN 'trunk_link'       THEN 0.80
        WHEN 'primary_link'     THEN 0.85
        WHEN 'secondary_link'   THEN 0.95
        WHEN 'tertiary_link'    THEN 1.05
        ELSE                         1.50
    END                             AS road_class_multiplier,

    -- Access multiplier — military routing aware
    -- 'permit': military permit road (preferred, 0.7×)
    -- 'no':     excluded above (cost=-1); set multiplier 1.0 as neutral
    -- 'private': avoid but don't block
    CASE access
        WHEN 'permit'           THEN 0.70   -- military-authorised, preferred
        WHEN 'designated'       THEN 0.80   -- designated route
        WHEN 'yes'              THEN 1.00   -- explicitly public
        WHEN 'permissive'       THEN 1.20
        WHEN 'unknown'          THEN 1.50
        WHEN 'destination'      THEN 1.80
        WHEN 'agricultural'     THEN 2.00
        WHEN 'customers'        THEN 2.00
        WHEN 'private'          THEN 2.50
        WHEN 'delivery'         THEN 2.50
        WHEN 'restricted'       THEN 3.00
        ELSE                         1.00   -- NULL or unknown = neutral
    END                             AS access_cost_multiplier,

    -- A* heuristic columns in geographic degrees (pgr_astar requirement)
    ST_X(ST_Transform(ST_StartPoint(way), 4326))    AS x1,
    ST_Y(ST_Transform(ST_StartPoint(way), 4326))    AS y1,
    ST_X(ST_Transform(ST_EndPoint(way),   4326))    AS x2,
    ST_Y(ST_Transform(ST_EndPoint(way),   4326))    AS y2

FROM (
    -- Deduplicate by osm_id: planet_osm_line contains duplicate osm_ids
    -- when a way is a member of multiple OSM relations.
    -- Keep the row with the longest geometry per osm_id.
    SELECT *,
        ROW_NUMBER() OVER (
            PARTITION BY osm_id
            ORDER BY ST_Length(way) DESC
        ) AS rn
    FROM planet_osm_line
    WHERE
        highway IN (
            'motorway', 'motorway_link',
            'trunk', 'trunk_link',
            'primary', 'primary_link',
            'secondary', 'secondary_link',
            'tertiary', 'tertiary_link',
            'unclassified',
            'residential',
            'service',
            'living_street',
            'road',
            'track'
        )
        AND (access IS NULL OR access != 'no')
        AND osm_id IS NOT NULL
        AND osm_id > 0
        AND ST_IsValid(way)
        AND ST_GeometryType(way) = 'ST_LineString'
) AS deduped
WHERE rn = 1;

\echo '[build-routing] Insert complete. Row count:'
SELECT COUNT(*) AS inserted_ways FROM routing_graph;

\echo '[build-routing] Edge cost sanity check (should all be > 0):'
SELECT
    COUNT(*) FILTER (WHERE cost > 0)         AS forward_passable,
    COUNT(*) FILTER (WHERE cost = -1)        AS forward_impassable,
    COUNT(*) FILTER (WHERE reverse_cost > 0) AS reverse_passable,
    COUNT(*) FILTER (WHERE reverse_cost = -1) AS reverse_impassable
FROM routing_graph;

-- NOTE: Topology build uses pgr_extractVertices (pgRouting 4.0 API).
-- pgr_createTopology was removed in pgRouting 4.0.
-- The Makefile runs the topology step after this script completes.
-- x1,y1,x2,y2 are populated during INSERT above (not in a separate UPDATE step).

\echo '[build-routing] Population complete. Next: pgr_extractVertices topology build (called by Makefile).'
