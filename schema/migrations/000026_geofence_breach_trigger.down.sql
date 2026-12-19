DROP TRIGGER IF EXISTS asset_positions_geofence_check ON asset_positions;
DROP FUNCTION IF EXISTS check_geofence_breach();
DELETE FROM schema_migrations WHERE version = '000026';
