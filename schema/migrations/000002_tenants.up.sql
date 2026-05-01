-- SENTINEL — Migration 000002: Tenants
-- The root of the multi-tenant model.
-- Every other tenant-scoped table references tenants(id).

CREATE TABLE tenants (
    id                      uuid        PRIMARY KEY DEFAULT uuid_generate_v4(),
    name                    text        NOT NULL,
    code                    text        NOT NULL UNIQUE,   -- e.g. 'GNDFORCE', 'AIRCOMP'
    classification_ceiling  text        NOT NULL DEFAULT 'UNCLASSIFIED'
                                        CHECK (classification_ceiling IN (
                                            'UNCLASSIFIED', 'CONFIDENTIAL', 'SECRET'
                                        )),
    is_active               boolean     NOT NULL DEFAULT true,
    created_at              timestamptz NOT NULL DEFAULT now()
);

COMMENT ON TABLE tenants IS
    'Independent operational commands — battalions, squadrons, partner forces, UN elements. '
    'Each tenant is fully isolated via PostgreSQL Row-Level Security. '
    'The Joint Operations Commander role reads across tenants; see migration 000014.';

COMMENT ON COLUMN tenants.code IS
    'Short uppercase identifier. Used in audit logs and health endpoints. '
    'Never changes after creation.';

COMMENT ON COLUMN tenants.classification_ceiling IS
    'Maximum classification level this tenant may access. '
    'Enforced at the application layer — not by RLS directly.';
