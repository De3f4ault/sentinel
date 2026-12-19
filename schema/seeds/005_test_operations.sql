-- SENTINEL — Seed: Test Operations
-- One active operation per tenant for AAR testing.
-- type is required (NOT NULL, no default) since migration 000027.

INSERT INTO operations (id, tenant_id, name, code, status, type, classification, commander_id, created_by, actual_start, area_of_ops) VALUES
(
    'b2000000-0000-0000-0000-000000000001',
    'a0000000-0000-0000-0000-000000000001',
    'Operation Iron Shield',
    'IRONSHIELD',
    'active',
    'cordon',
    'CONFIDENTIAL',
    'a1000000-0000-0000-0000-000000000001',
    'a1000000-0000-0000-0000-000000000001',
    now(),
    ST_GeomFromText('POLYGON((35.5 4.5, 37.0 4.5, 37.0 5.5, 35.5 5.5, 35.5 4.5))', 4326)
),
(
    'b2000000-0000-0000-0000-000000000002',
    'b0000000-0000-0000-0000-000000000002',
    'Operation Blue Watch',
    'BLUEWATCH',
    'active',
    'patrol',
    'UNCLASSIFIED',
    'a1000000-0000-0000-0000-000000000003',
    'a1000000-0000-0000-0000-000000000003',
    now(),
    ST_GeomFromText('POLYGON((35.5 4.5, 37.0 4.5, 37.0 5.5, 35.5 5.5, 35.5 4.5))', 4326)
)
ON CONFLICT (id) DO UPDATE SET
    type   = EXCLUDED.type,
    status = EXCLUDED.status;

