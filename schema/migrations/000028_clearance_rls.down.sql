-- SENTINEL — Migration 000028: Rollback

DROP POLICY IF EXISTS operations_clearance_enforcement ON operations;
DROP POLICY IF EXISTS geofences_clearance_enforcement ON geofences;
DROP FUNCTION IF EXISTS clearance_level(text);

DELETE FROM schema_migrations WHERE version = '000028';
