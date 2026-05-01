-- SENTINEL — Seed: Test Tenants
-- Two coalition partners for demo and testing.

INSERT INTO tenants (id, name, code, classification_ceiling, colour, theatre_bbox) VALUES
(
    'a0000000-0000-0000-0000-000000000001',
    'Ground Force Alpha',
    'ALPHA',
    'SECRET',
    '#EF4444',  -- Red
    ST_GeomFromText('POLYGON((35.5 4.5, 37.0 4.5, 37.0 5.5, 35.5 5.5, 35.5 4.5))', 4326)
),
(
    'b0000000-0000-0000-0000-000000000002',
    'Partner Nation Bravo',
    'BRAVO',
    'CONFIDENTIAL',
    '#3B82F6',  -- Blue
    ST_GeomFromText('POLYGON((35.5 4.5, 37.0 4.5, 37.0 5.5, 35.5 5.5, 35.5 4.5))', 4326)
);
