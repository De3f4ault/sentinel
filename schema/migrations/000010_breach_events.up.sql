-- SENTINEL — Migration 000010: Breach Events
-- Added: distance_from_boundary, speed_at_breach, heading, operation_id.

CREATE TABLE breach_events (
    id                      uuid                    PRIMARY KEY DEFAULT uuid_generate_v4(),
    seq                     bigserial               UNIQUE NOT NULL,
    tenant_id               uuid                    NOT NULL REFERENCES tenants(id),
    asset_id                uuid                    NOT NULL REFERENCES assets(id),
    geofence_id             uuid                    NOT NULL REFERENCES geofences(id),
    operation_id            uuid                    REFERENCES operations(id),
    breach_type             text                    NOT NULL CHECK (breach_type IN ('entry', 'exit')),
    asset_position          geometry(Point, 4326)   NOT NULL,
    -- Breach context — enables intent assessment
    distance_from_boundary_m double precision,      -- How far inside/outside the boundary
    speed_at_breach_knots   double precision,       -- Speed at moment of breach
    heading_at_breach_deg   double precision,       -- Heading at moment of breach
    --
    detected_at             timestamptz             NOT NULL DEFAULT now(),
    acknowledged            boolean                 NOT NULL DEFAULT false,
    acknowledged_by         uuid                    REFERENCES users(id),
    acknowledged_at         timestamptz
);

CREATE INDEX breach_events_tenant_unacked_idx ON breach_events (tenant_id, acknowledged) WHERE acknowledged = false;
CREATE INDEX breach_events_seq_idx ON breach_events (seq);
CREATE INDEX breach_events_asset_idx ON breach_events (asset_id, detected_at DESC);
CREATE INDEX breach_events_operation_idx ON breach_events (operation_id) WHERE operation_id IS NOT NULL;

ALTER TABLE breach_events ENABLE ROW LEVEL SECURITY;
CREATE POLICY breach_events_tenant_isolation ON breach_events AS RESTRICTIVE USING (tenant_id = current_tenant_id());

GRANT SELECT, INSERT, UPDATE ON breach_events TO sentinel_api;
GRANT INSERT ON breach_events TO sentinel_daemon;
GRANT SELECT ON breach_events TO sentinel_joc, sentinel_worker;
GRANT USAGE ON SEQUENCE breach_events_seq_seq TO sentinel_daemon, sentinel_api;

-- NOTIFY trigger — fires after INSERT, payload always empty
CREATE OR REPLACE FUNCTION breach_events_notify_trigger() RETURNS trigger AS $$
BEGIN
    PERFORM pg_notify('breach_channel', '');
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER breach_events_after_insert
    AFTER INSERT ON breach_events
    FOR EACH ROW EXECUTE FUNCTION breach_events_notify_trigger();
