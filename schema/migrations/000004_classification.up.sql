-- SENTINEL — Migration 000004: Classification
-- Data classification system — row-level classification tags.
-- Applied to assets, geofences, threat events, and routes.

CREATE TYPE classification_level AS ENUM (
    'UNCLASSIFIED',
    'CONFIDENTIAL',
    'SECRET'
);

COMMENT ON TYPE classification_level IS
    'Data classification levels for SENTINEL rows. '
    'Applied per-row on assets, geofences, threat_events, and routes. '
    'The application enforces that users cannot read rows classified above '
    'their clearance level. This is enforced in application middleware '
    '(api/sentinel/middleware/classification.py), not in RLS directly, '
    'because clearance level is a user attribute, not a tenant attribute.';


-- ---------------------------------------------------------------------------
-- RBAC roles enum
-- ---------------------------------------------------------------------------

CREATE TYPE sentinel_role AS ENUM (
    'Commander',    -- Full read/write within tenant; can task assets
    'Analyst',      -- Read all data; can annotate; cannot task
    'Operator',     -- Read/write own asset positions; limited visibility
    'Observer',     -- Read-only; limited to UNCLASSIFIED
    'JOC'           -- Cross-tenant read; no write
);

COMMENT ON TYPE sentinel_role IS
    'Role determines what a user can see and do within their tenant. '
    'JOC is a special role granting cross-tenant read access. '
    'Role assignment is stored in the users table (Phase 1 seed data); '
    'enforced in api/sentinel/auth/rbac.py.';
