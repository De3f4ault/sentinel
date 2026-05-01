DROP TRIGGER IF EXISTS asset_positions_update_last ON asset_positions;
DROP FUNCTION IF EXISTS update_asset_last_position();
DROP TABLE IF EXISTS asset_positions CASCADE;
