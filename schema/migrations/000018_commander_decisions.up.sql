-- SENTINEL — Migration 000018: Commander Decisions
-- Command history for AAR replay — what commanders did, not just what happened.

CREATE TABLE commander_decisions (
    id              uuid                    PRIMARY KEY DEFAULT uuid_generate_v4(),
    tenant_id       uuid                    NOT NULL REFERENCES tenants(id),
    operation_id    uuid                    REFERENCES operations(id),
    user_id         uuid                    NOT NULL REFERENCES users(id),
    decision_type   decision_type           NOT NULL,
    classification  classification_level    NOT NULL DEFAULT 'UNCLASSIFIED',
    summary         text                    NOT NULL,   -- Human-readable: "Rerouted ALPHA-V01 via Route BRAVO"
    details         jsonb                   NOT NULL DEFAULT '{}',
    -- References to affected entities (all nullable — not every decision targets all types)
    asset_id        uuid                    REFERENCES assets(id),
    geofence_id     uuid                    REFERENCES geofences(id),
    route_id        uuid                    REFERENCES active_routes(id),
    decided_at      timestamptz             NOT NULL DEFAULT now()
);

CREATE INDEX commander_decisions_tenant_idx ON commander_decisions (tenant_id, decided_at DESC);
CREATE INDEX commander_decisions_op_idx     ON commander_decisions (operation_id) WHERE operation_id IS NOT NULL;
CREATE INDEX commander_decisions_user_idx   ON commander_decisions (user_id, decided_at DESC);

ALTER TABLE commander_decisions ENABLE ROW LEVEL SECURITY;
CREATE POLICY commander_decisions_tenant_isolation ON commander_decisions AS RESTRICTIVE USING (tenant_id = current_tenant_id());

GRANT SELECT, INSERT ON commander_decisions TO sentinel_api;
GRANT SELECT ON commander_decisions TO sentinel_joc, sentinel_worker;
