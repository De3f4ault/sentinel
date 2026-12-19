-- =============================================================================
-- build_routing_topology.sql
-- pgRouting 4.0 topology build for routing_graph.
--
-- Called by: make build-routing (after build_routing_graph.sql completes)
-- pgRouting version: 4.0.1 (pgr_createTopology REMOVED — use pgr_extractVertices)
--
-- What this does:
--   1. Call pgr_extractVertices to generate a vertex table with IDs + coordinates
--   2. Spatial-join each edge's start/end point to the nearest vertex
--   3. Populate routing_graph.source and routing_graph.target
--
-- After this script, pgr_astar can be called with routing_graph.
-- =============================================================================

\echo '[topology] Dropping old vertex table if exists...'
DROP TABLE IF EXISTS routing_graph_vertices CASCADE;

\echo '[topology] Building vertex table via pgr_extractVertices...'
\echo '[topology] This may take several minutes on 1.28M edges.'

CREATE TABLE routing_graph_vertices AS
SELECT id, x, y, geom
FROM pgr_extractVertices(
    'SELECT id, geom FROM routing_graph ORDER BY id'
);

ALTER TABLE routing_graph_vertices ADD PRIMARY KEY (id);
CREATE INDEX routing_graph_vertices_geom_idx
    ON routing_graph_vertices USING GIST (geom);

SELECT COUNT(*) AS vertex_count FROM routing_graph_vertices;

\echo '[topology] Populating routing_graph.source from vertex start points...'

UPDATE routing_graph rg
SET source = v.id
FROM routing_graph_vertices v
WHERE ST_DWithin(
    ST_StartPoint(rg.geom),
    v.geom,
    0.00001   -- ~1 metre tolerance in degrees
)
AND rg.source IS NULL;

\echo '[topology] Populating routing_graph.target from vertex end points...'

UPDATE routing_graph rg
SET target = v.id
FROM routing_graph_vertices v
WHERE ST_DWithin(
    ST_EndPoint(rg.geom),
    v.geom,
    0.00001
)
AND rg.target IS NULL;

\echo '[topology] Topology complete. Verification:'

SELECT
    COUNT(*)                                    AS total_edges,
    COUNT(*) FILTER (WHERE source IS NOT NULL)  AS edges_with_source,
    COUNT(*) FILTER (WHERE target IS NOT NULL)  AS edges_with_target,
    COUNT(*) FILTER (WHERE source IS NULL OR target IS NULL) AS incomplete_edges
FROM routing_graph;

-- Edges with incomplete topology are unusable by pgr_astar.
-- A small number (<1%) is acceptable due to geometry precision at road intersections.
-- If incomplete_edges > 1% of total, check tolerance value above.

\echo '[topology] Vertex table row count:'
SELECT COUNT(*) AS vertices FROM routing_graph_vertices;

\echo '[topology] Done. routing_graph is ready for pgr_astar queries.'
