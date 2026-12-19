-- =============================================================================
-- Migration 000031 DOWN — routing_graph rollback
-- =============================================================================
DROP TRIGGER IF EXISTS trg_notify_route_channel ON threat_events;
DROP FUNCTION IF EXISTS notify_route_channel();
DROP INDEX IF EXISTS active_routes_geom_idx;
DROP INDEX IF EXISTS routing_graph_geom_idx;
DROP INDEX IF EXISTS routing_graph_source_idx;
DROP INDEX IF EXISTS routing_graph_target_idx;
DROP TABLE IF EXISTS routing_graph CASCADE;
-- Note: routing_graph_vertices_pgr is created by pgr_createTopology — also drop it
DROP TABLE IF EXISTS routing_graph_vertices_pgr CASCADE;
DROP TABLE IF EXISTS routing_graph_edges_pgr    CASCADE;
-- Do NOT drop threat_events or active_routes — they predate this migration
-- Do NOT drop pgrouting extension — other objects may depend on it
