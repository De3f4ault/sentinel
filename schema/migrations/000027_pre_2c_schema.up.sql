-- SENTINEL — Migration 000027: Pre-2C Schema Hardening
--
-- PURPOSE
-- -------
-- Lock in non-negotiable schema additions before any Phase 2C routes are
-- written. Every column added here is cheap now and exponentially expensive
-- after operational data accumulates.
--
-- WHAT THIS MIGRATION DOES
-- ------------------------
-- 1. CREATE TYPE operation_type — richer than operation_status, drives map
--    rendering, geofence relationships, breach alert severity, route planning.
--    Added to operations table as a required column.
--
-- 2. ALTER geofences ADD operation_id — nullable FK to operations. Enables
--    "show all geofences for OP IRON SHIELD" as a trivial FK join instead of
--    expensive spatial intersection. Required for Phase 4 threat-operation
--    correlation.
--
-- 3. ALTER asset_positions ADD source — provenance column using the existing
--    asset_source enum. Mandatory before Phase 3 AIS/ADS-B feeds connect.
--    Without it every historical position loses provenance permanently.
--
-- 4. ALTER breach_events ADD denormalized context columns — self-describing
--    audit log for Phase 5 AAR without expensive joins at query time.
--    Populated by the updated breach trigger in 000029.
--
-- 5. ALTER TYPE asset_type ADD VALUES — expand the asset type enum now.
--    PostgreSQL allows ADD VALUE but not REMOVE VALUE. Expand generously,
--    constrain with application logic.
--
-- WHAT THIS MIGRATION DELIBERATELY DOES NOT DO
-- ---------------------------------------------
-- - Does not create the operations table (exists since 000009).
-- - Does not add breach_events.operation_id (exists since 000010).
-- - Does not modify the breach trigger (done in 000029 after 000028 security).
-- - Does not create operation_admin_coverage (000030, during 2C Phase 1).

-- ---------------------------------------------------------------------------
-- 1. operation_type enum
-- ---------------------------------------------------------------------------
-- Separate from operation_status (planning/active/completed/cancelled).
-- operation_type describes WHAT the operation IS; operation_status describes
-- WHERE IT IS in its lifecycle. Two orthogonal axes.

CREATE TYPE operation_type AS ENUM (
    'patrol',        -- moving element through AO corridor
    'observation',   -- static ISR position
    'cordon',        -- perimeter around objective
    'transit',       -- point-to-point movement
    'isr',           -- dedicated intelligence collection
    'qrf',           -- quick reaction force deployment
    'logistics',     -- resupply, MEDEVAC, admin movement
    'checkpoint',    -- fixed control point
    'humanitarian',  -- civil affairs, HA/DR
    'other'          -- catchall
);

-- Add to operations table
-- DEFAULT 'other' allows existing rows to populate without error.
-- Application layer will enforce non-null on new inserts.
ALTER TABLE operations
    ADD COLUMN type operation_type NOT NULL DEFAULT 'other';

-- Remove default after backfill — new rows must explicitly specify type.
ALTER TABLE operations
    ALTER COLUMN type DROP DEFAULT;

-- Index: supports "show all active patrol operations" queries in 2C sidebar
CREATE INDEX operations_type_status_idx ON operations (tenant_id, type, status);

-- ---------------------------------------------------------------------------
-- 2. geofences.operation_id — nullable FK
-- ---------------------------------------------------------------------------
-- Nullable: no geofence is required to belong to an operation.
-- When set: enables trivial FK join for "all geofences in this operation".
-- When deactivating an operation, a future trigger can cascade to geofences.

ALTER TABLE geofences
    ADD COLUMN operation_id uuid REFERENCES operations(id);

-- Partial index: only index rows where operation_id IS NOT NULL
CREATE INDEX geofences_operation_idx
    ON geofences (operation_id)
    WHERE operation_id IS NOT NULL;

COMMENT ON COLUMN geofences.operation_id IS
    'Optional FK to operations. When set, this geofence is scoped to that '
    'operation and will be deactivated when the operation completes. '
    'NULL = standing geofence not tied to a specific operation.';

-- ---------------------------------------------------------------------------
-- 3. asset_positions.source — provenance column
-- ---------------------------------------------------------------------------
-- Uses the existing asset_source enum ('gps_daemon', 'adsb', 'manual').
-- All existing rows get 'manual' (the safest truthful default).
-- Phase 3 AIS/ADS-B ingestion sets 'adsb' or the appropriate source value.
-- The velocity check trigger in 000029 will validate source on INSERT.

-- Extend the existing enum with values needed for Phase 3+
-- ADD VALUE IF NOT EXISTS is safe — no-op if value already present.
ALTER TYPE asset_source ADD VALUE IF NOT EXISTS 'ais';
ALTER TYPE asset_source ADD VALUE IF NOT EXISTS 'sigint';
ALTER TYPE asset_source ADD VALUE IF NOT EXISTS 'simulated';

-- Add the source column
ALTER TABLE asset_positions
    ADD COLUMN source asset_source NOT NULL DEFAULT 'manual';

-- Index: supports "show only AIS-derived tracks" queries in Phase 3
CREATE INDEX asset_positions_source_idx
    ON asset_positions (asset_id, source, recorded_at DESC);

COMMENT ON COLUMN asset_positions.source IS
    'Provenance of this position fix. '
    'gps_daemon = direct GPS device via sentinel-daemon. '
    'adsb = ADS-B transponder (Phase 3 air feed). '
    'ais = AIS maritime transponder (Phase 3 maritime feed). '
    'manual = operator-entered position. '
    'sigint = signals intelligence derived position. '
    'simulated = test/exercise data — excluded from AAR by default.';

-- ---------------------------------------------------------------------------
-- 4. breach_events — denormalized context columns
-- ---------------------------------------------------------------------------
-- Self-describing audit log: the breach record carries its own human-readable
-- context so Phase 5 AAR queries need no joins to reconstruct what happened.
-- These columns are populated by the updated trigger in migration 000029.
-- They are NULL until 000029 is applied and new breaches occur.

ALTER TABLE breach_events
    ADD COLUMN asset_callsign      text,          -- denorm from assets.callsign at breach time
    ADD COLUMN geofence_name       text,          -- denorm from geofences.name at breach time
    ADD COLUMN admin_district      text,          -- reverse-geocoded via ST_Within(admin_boundaries)
    ADD COLUMN admin_country_code  text;          -- ISO 3166-1 alpha-2 at breach location

COMMENT ON COLUMN breach_events.asset_callsign IS
    'Callsign of the asset at breach time, denormalized from assets.callsign. '
    'Assets can be renamed — this records the callsign as it was at the moment of breach.';

COMMENT ON COLUMN breach_events.geofence_name IS
    'Name of the geofence at breach time, denormalized from geofences.name. '
    'Geofences can be renamed — this records the name as it was at the moment of breach.';

COMMENT ON COLUMN breach_events.admin_district IS
    'Administrative district at the breach location, populated via PostGIS '
    'ST_Within lookup against admin_boundaries at INSERT time. '
    'NULL if admin_boundaries table has no coverage for this location.';

COMMENT ON COLUMN breach_events.admin_country_code IS
    'ISO 3166-1 alpha-2 country code at the breach location. '
    'Populated from admin_boundaries.iso_code at INSERT time.';

-- ---------------------------------------------------------------------------
-- 5. asset_type enum expansion
-- ---------------------------------------------------------------------------
-- Cannot remove enum values after data exists — expand generously now.
-- Existing rows are unaffected. Application logic enforces narrower constraints.

ALTER TYPE asset_type ADD VALUE IF NOT EXISTS 'fixed_wing';
ALTER TYPE asset_type ADD VALUE IF NOT EXISTS 'rotary_wing';
ALTER TYPE asset_type ADD VALUE IF NOT EXISTS 'maritime_surface';
ALTER TYPE asset_type ADD VALUE IF NOT EXISTS 'maritime_subsurface';
ALTER TYPE asset_type ADD VALUE IF NOT EXISTS 'isr_platform';
ALTER TYPE asset_type ADD VALUE IF NOT EXISTS 'c2_node';
ALTER TYPE asset_type ADD VALUE IF NOT EXISTS 'logistics_vehicle';
ALTER TYPE asset_type ADD VALUE IF NOT EXISTS 'qrf_unit';

-- ---------------------------------------------------------------------------
-- Migration record
-- ---------------------------------------------------------------------------
INSERT INTO schema_migrations (version, applied_at)
VALUES ('000027', now())
ON CONFLICT (version) DO NOTHING;
