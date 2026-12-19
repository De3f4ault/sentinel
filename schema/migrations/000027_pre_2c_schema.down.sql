-- SENTINEL — Migration 000027: Rollback
-- Reverses pre-2C schema hardening additions in reverse order.
-- NOTE: PostgreSQL cannot DROP enum values once added — the ALTER TYPE
-- ADD VALUE lines in the up migration are irreversible. The down migration
-- removes only the columns and indexes added.

-- 5. asset_type — enum values cannot be removed in Postgres.
--    No action possible here.

-- 4. breach_events denormalized columns
ALTER TABLE breach_events
    DROP COLUMN IF EXISTS admin_country_code,
    DROP COLUMN IF EXISTS admin_district,
    DROP COLUMN IF EXISTS geofence_name,
    DROP COLUMN IF EXISTS asset_callsign;

-- 3. asset_positions.source
DROP INDEX IF EXISTS asset_positions_source_idx;
ALTER TABLE asset_positions DROP COLUMN IF EXISTS source;
-- asset_source enum values (ais, sigint, simulated) cannot be removed.

-- 2. geofences.operation_id
DROP INDEX IF EXISTS geofences_operation_idx;
ALTER TABLE geofences DROP COLUMN IF EXISTS operation_id;

-- 1. operation_type enum + operations.type column
DROP INDEX IF EXISTS operations_type_status_idx;
ALTER TABLE operations DROP COLUMN IF EXISTS type;
DROP TYPE IF EXISTS operation_type;

DELETE FROM schema_migrations WHERE version = '000027';
