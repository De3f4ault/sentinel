-- SENTINEL — Seed: Test Operations
-- One active operation per tenant for AAR testing.

INSERT INTO operations (id, tenant_id, name, code, status, classification, commander_id, created_by, actual_start, area_of_ops) VALUES
(
    'op000000-0000-0000-0000-000000000001',
    'a0000000-0000-0000-0000-000000000001',
    'Operation Iron Shield',
    'IRONSHIELD',
    'active',
    'CONFIDENTIAL',
    'u0000000-0000-0000-0000-000000000001',
    'u0000000-0000-0000-0000-000000000001',
    now(),
    ST_GeomFromText('POLYGON((35.5 4.5, 37.0 4.5, 37.0 5.5, 35.5 5.5, 35.5 4.5))', 4326)
),
(
    'op000000-0000-0000-0000-000000000002',
    'b0000000-0000-0000-0000-000000000002',
    'Operation Blue Watch',
    'BLUEWATCH',
    'active',
    'UNCLASSIFIED',
    'u0000000-0000-0000-0000-000000000003',
    'u0000000-0000-0000-0000-000000000003',
    now(),
    ST_GeomFromText('POLYGON((35.5 4.5, 37.0 4.5, 37.0 5.5, 35.5 5.5, 35.5 4.5))', 4326)
);
