-- =============================================================================
-- Migration 000032 — Phase 3 Live Feed Infrastructure
-- =============================================================================
-- Three additions:
--
--   1. asset_feed_identifiers  — maps MMSI/ICAO24/device-ID → asset UUID
--   2. asset_positions.superseded_by — nullable FK for deduplication
--   3. Index: asset_positions(asset_id, recorded_at DESC) for dedup window query
--
-- Pre-conditions verified (2026-05-16):
--   asset_source enum:  gps_daemon | adsb | manual | ais | sigint | simulated
--   Both 'ais' and 'adsb' present — no enum ALTER needed.
-- =============================================================================

-- ---------------------------------------------------------------------------
-- 1. asset_feed_identifiers
--    Maps external feed IDs (MMSI, ICAO24, GPS serial) to SENTINEL asset UUIDs.
--    One asset may have multiple feed identifiers (e.g. AIS + ADS-B on same vessel).
--    feed_type + feed_id is the natural PK — globally unique across feed types.
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS asset_feed_identifiers (
    asset_id    uuid        NOT NULL REFERENCES assets(id)   ON DELETE CASCADE,
    tenant_id   uuid        NOT NULL REFERENCES tenants(id)  ON DELETE CASCADE,
    feed_type   text        NOT NULL CHECK (feed_type IN ('ais', 'adsb', 'gps')),
    feed_id     text        NOT NULL,   -- MMSI (9 digits), ICAO24 (6 hex), or GPS serial
    label       text,                   -- human-readable: "Gulf Pioneer AIS", "F-18 transponder"
    is_active   boolean     NOT NULL DEFAULT true,
    created_at  timestamptz NOT NULL DEFAULT now(),
    updated_at  timestamptz NOT NULL DEFAULT now(),

    -- feed_type + feed_id is globally unique (a vessel has exactly one MMSI)
    PRIMARY KEY (feed_type, feed_id)
);

-- Index: look up by asset UUID (for "what feeds does this asset have?")
CREATE INDEX IF NOT EXISTS asset_feed_identifiers_asset_idx
    ON asset_feed_identifiers (asset_id);

-- Index: active identifiers by type (for ingest workers: "resolve MMSI 123456789")
CREATE INDEX IF NOT EXISTS asset_feed_identifiers_type_active_idx
    ON asset_feed_identifiers (feed_type, is_active)
    WHERE is_active = true;

-- RLS: same tenant isolation as assets
ALTER TABLE asset_feed_identifiers ENABLE ROW LEVEL SECURITY;

CREATE POLICY asset_feed_identifiers_tenant_isolation ON asset_feed_identifiers
    USING (tenant_id = current_tenant_id());

-- Worker role needs unrestricted write for ingest tasks
GRANT SELECT, INSERT, UPDATE            ON asset_feed_identifiers TO sentinel_worker;
GRANT SELECT, INSERT, UPDATE, DELETE    ON asset_feed_identifiers TO sentinel_migration;
-- Note: sentinel_readonly role does not exist in this stack.

-- ---------------------------------------------------------------------------
-- 2. asset_positions.superseded_by
--    bigint (no FK constraint) — asset_positions has a composite PK (id, recorded_at).
--    PostgreSQL requires the referenced column(s) to have a standalone unique
--    constraint for a self-referential FK. Adding UNIQUE(id) on a composite-PK
--    table is possible but expensive on a high-write telemetry table.
--    Design decision: store reference by value. The position_dedup Procrastinate
--    task owns integrity — it only sets superseded_by to IDs it just queried.
-- ---------------------------------------------------------------------------
ALTER TABLE asset_positions
    ADD COLUMN IF NOT EXISTS superseded_by bigint DEFAULT NULL;

COMMENT ON COLUMN asset_positions.superseded_by IS
    'ID of the winning position that supersedes this one. '
    'No FK constraint — composite PK (id, recorded_at) prevents self-reference FK. '
    'Integrity enforced by position_dedup Procrastinate task.';

-- Index: find superseded rows efficiently (for retention cleanup)
CREATE INDEX IF NOT EXISTS asset_positions_superseded_idx
    ON asset_positions (superseded_by)
    WHERE superseded_by IS NOT NULL;

-- ---------------------------------------------------------------------------
-- 3. Deduplication window index
--    Used by the dedup coroutine: find recent positions for the same asset
--    across sources within the ±5-second window.
--    Partial: only non-superseded rows matter for live display.
-- ---------------------------------------------------------------------------
CREATE INDEX IF NOT EXISTS asset_positions_dedup_window_idx
    ON asset_positions (asset_id, recorded_at DESC)
    WHERE superseded_by IS NULL;

-- ---------------------------------------------------------------------------
-- Verification
-- ---------------------------------------------------------------------------
DO $$
BEGIN
    ASSERT EXISTS (
        SELECT 1 FROM information_schema.tables
        WHERE table_name = 'asset_feed_identifiers'
    ), 'asset_feed_identifiers table missing';

    ASSERT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_name = 'asset_positions'
          AND column_name = 'superseded_by'
    ), 'asset_positions.superseded_by column missing';

    RAISE NOTICE 'Migration 000032 verified: asset_feed_identifiers + superseded_by';
END $$;
