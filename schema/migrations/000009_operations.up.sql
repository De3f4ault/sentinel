-- SENTINEL — Migration 000009: Operations
-- The unit of work for AAR replay and command accountability.

CREATE TABLE operations (
    id              uuid                    PRIMARY KEY DEFAULT uuid_generate_v4(),
    tenant_id       uuid                    NOT NULL REFERENCES tenants(id),
    name            text                    NOT NULL,    -- e.g. 'OP IRON SHIELD'
    code            text                    NOT NULL,    -- Short: 'IRONSHIELD'
    status          operation_status        NOT NULL DEFAULT 'planning',
    classification  classification_level    NOT NULL DEFAULT 'UNCLASSIFIED',
    commander_id    uuid                    REFERENCES users(id),
    area_of_ops     geometry(Polygon, 4326),
    planned_start   timestamptz,
    planned_end     timestamptz,
    actual_start    timestamptz,
    actual_end      timestamptz,
    objectives      text,
    created_by      uuid                    NOT NULL REFERENCES users(id),
    created_at      timestamptz             NOT NULL DEFAULT now(),
    metadata        jsonb                   NOT NULL DEFAULT '{}'
);

CREATE INDEX operations_tenant_idx  ON operations (tenant_id, status);
CREATE INDEX operations_aoo_idx     ON operations USING GIST (area_of_ops) WHERE area_of_ops IS NOT NULL;

ALTER TABLE operations ENABLE ROW LEVEL SECURITY;

CREATE POLICY operations_tenant_isolation ON operations
    AS RESTRICTIVE
    USING (tenant_id = current_tenant_id());

GRANT SELECT, INSERT, UPDATE ON operations TO sentinel_api;
GRANT SELECT ON operations TO sentinel_joc, sentinel_worker;

COMMENT ON TABLE operations IS
    'Military operations — the unit of AAR replay and command accountability. '
    'Assets, routes, breaches, and commander decisions reference operation_id. '
    'AAR reconstructs an operation by querying all related entities between '
    'actual_start and actual_end.';
