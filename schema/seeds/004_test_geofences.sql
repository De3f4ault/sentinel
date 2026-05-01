-- SENTINEL — Seed: Test Geofences
-- Exclusion zone matching breach_scenario.nmea geography (~5°N, 36°E).
-- BRAVO-V01 crosses this zone at T+30s in the demo.

INSERT INTO geofences (id, tenant_id, name, zone_type, boundary, applies_to, created_by) VALUES
(
    'ff000000-0000-0000-0000-000000000001',
    'a0000000-0000-0000-0000-000000000001',
    'Alpha Exclusion Zone',
    'exclusion',
    ST_GeomFromText('POLYGON((36.0 5.01, 36.02 5.01, 36.02 4.99, 36.0 4.99, 36.0 5.01))', 4326),
    '{}',  -- All asset types
    'a1000000-0000-0000-0000-000000000001'  -- ALPHA commander
),
-- Observation zone (no breach alert)
(
    'ff000000-0000-0000-0000-000000000002',
    'a0000000-0000-0000-0000-000000000001',
    'Alpha FOB Perimeter',
    'forward_ob',
    ST_GeomFromText('POLYGON((35.99 5.005, 36.01 5.005, 36.01 4.995, 35.99 4.995, 35.99 5.005))', 4326),
    '{}',
    'a1000000-0000-0000-0000-000000000001'
),
-- No-fly zone with altitude bounds
(
    'ff000000-0000-0000-0000-000000000003',
    'a0000000-0000-0000-0000-000000000001',
    'Restricted Airspace Alpha',
    'no_fly',
    ST_GeomFromText('POLYGON((35.95 5.05, 36.05 5.05, 36.05 4.95, 35.95 4.95, 35.95 5.05))', 4326),
    '{uav,aircraft}',
    'a1000000-0000-0000-0000-000000000001'
);

-- Set altitude bounds on the no-fly zone
UPDATE geofences SET altitude_floor_m = 100.0, altitude_ceiling_m = 3000.0
WHERE id = 'ff000000-0000-0000-0000-000000000003';
