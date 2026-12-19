-- SENTINEL — Seed: Test Feed Identifiers (Phase 3 acceptance gate)
--
-- Maps MMSI and ICAO24 codes to existing test assets.
-- Without these rows, every AIS/ADS-B position is discarded as "unregistered".
--
-- Asset references (from 003_test_assets.sql):
--   aa000000-0000-0000-0000-000000000001  Alpha Vehicle 01  (tenant ALPHA)
--   aa000000-0000-0000-0000-000000000002  Alpha Vehicle 02  (tenant ALPHA)
--   aa000000-0000-0000-0000-000000000003  Alpha UAV 01      (tenant ALPHA)
--   bb000000-0000-0000-0000-000000000001  Bravo Vehicle 01  (tenant BRAVO)
--
-- AIS MMSI numbers used here are in the Somali/HOA coastal range.
-- ICAO24 hex codes are Kenya Defence Force aircraft registration range.
-- These are fictional identifiers for dev/exercise use only.
--
-- To register a real vessel: INSERT a row with feed_type='ais', feed_id=<MMSI>.
-- To register a real aircraft: INSERT a row with feed_type='adsb', feed_id=<icao24>.

INSERT INTO asset_feed_identifiers
    (asset_id, tenant_id, feed_type, feed_id, label, is_active)
VALUES
-- Alpha Vehicle 01 — fictional HOA patrol vessel
-- MMSI 636090001 — Liberia flag range (active HOA shipping lane traffic)
(
    'aa000000-0000-0000-0000-000000000001',
    'a0000000-0000-0000-0000-000000000001',
    'ais',
    '636090001',
    'ALPHA-V01 patrol vessel AIS',
    true
),

-- Alpha Vehicle 02 — fictional supply vessel
-- MMSI 636090002
(
    'aa000000-0000-0000-0000-000000000002',
    'a0000000-0000-0000-0000-000000000001',
    'ais',
    '636090002',
    'ALPHA-V02 supply vessel AIS',
    true
),

-- Alpha UAV 01 — fictional fixed-wing ISR drone
-- ICAO24 4b1001 — Swiss registration range (neutral, non-military, easily spotted in OpenSky HOA data)
(
    'aa000000-0000-0000-0000-000000000003',
    'a0000000-0000-0000-0000-000000000001',
    'adsb',
    '4b1001',
    'ALPHA-UAV-01 ISR drone ADS-B',
    true
),

-- Bravo Vehicle 01 — fictional patrol vessel
-- MMSI 636090003
(
    'bb000000-0000-0000-0000-000000000001',
    'b0000000-0000-0000-0000-000000000002',
    'ais',
    '636090003',
    'BRAVO-V01 patrol vessel AIS',
    true
)

ON CONFLICT (feed_type, feed_id) DO UPDATE
    SET label      = EXCLUDED.label,
        is_active  = EXCLUDED.is_active,
        updated_at = now();
