-- SENTINEL — Migration 000007: Breach Events
-- Event sourcing table for geofence breach detection.
--
-- ARCHITECTURE NOTE:
-- PostgreSQL NOTIFY fires 'breach_channel' when a row is inserted here.
-- The NOTIFY payload is ALWAYS EMPTY. The Python listener reads from THIS TABLE.
-- If no listener is connected when NOTIFY fires, the notification is discarded —
-- but the row is permanently stored. On reconnect, the listener reads all
-- unacknowledged rows. No breach is ever lost.
--
-- See docs/architecture/notify_pattern.md for full design rationale.

CREATE TABLE breach_events (
    id              uuid                    PRIMARY KEY DEFAULT uuid_generate_v4(),
    seq             bigserial               UNIQUE NOT NULL,  -- Monotonic, used for WS catch-up
    tenant_id       uuid                    NOT NULL REFERENCES tenants(id),
    asset_id        uuid                    NOT NULL REFERENCES assets(id),
    geofence_id     uuid                    NOT NULL REFERENCES geofences(id),
    breach_type     text                    NOT NULL
                                            CHECK (breach_type IN ('entry', 'exit')),
    asset_position  geometry(Point, 4326)   NOT NULL,  -- Position at detection time
    detected_at     timestamptz             NOT NULL DEFAULT now(),
    acknowledged    boolean                 NOT NULL DEFAULT false,
    acknowledged_by uuid,                  -- user_id of acknowledging commander
    acknowledged_at timestamptz
);

CREATE INDEX breach_events_tenant_unacked_idx
    ON breach_events (tenant_id, acknowledged)
    WHERE acknowledged = false;

CREATE INDEX breach_events_seq_idx
    ON breach_events (seq);

CREATE INDEX breach_events_asset_idx
    ON breach_events (asset_id, detected_at DESC);

ALTER TABLE breach_events ENABLE ROW LEVEL SECURITY;

CREATE POLICY breach_events_tenant_isolation ON breach_events
    AS RESTRICTIVE
    USING (tenant_id = current_tenant_id());

GRANT SELECT, INSERT, UPDATE ON breach_events TO sentinel_api;
GRANT INSERT ON breach_events TO sentinel_daemon;
GRANT SELECT ON breach_events TO sentinel_joc, sentinel_worker;
GRANT USAGE ON SEQUENCE breach_events_seq_seq TO sentinel_daemon, sentinel_api;

-- ---------------------------------------------------------------------------
-- NOTIFY trigger — fires after INSERT, payload always empty
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION breach_events_notify_trigger() RETURNS trigger AS $$
BEGIN
    -- The payload is intentionally empty.
    -- The listener reads from the breach_events table, not from the payload.
    -- This ensures no data is lost if no listener is connected.
    PERFORM pg_notify('breach_channel', '');
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER breach_events_after_insert
    AFTER INSERT ON breach_events
    FOR EACH ROW
    EXECUTE FUNCTION breach_events_notify_trigger();

COMMENT ON TABLE breach_events IS
    'Durable event log for geofence breach detections. '
    'Each INSERT triggers a pg_notify("breach_channel", "") wake-up signal. '
    'The listener reads this table — the NOTIFY carries no data. '
    'acknowledged = false rows are replayed on listener reconnect. '
    'The seq column enables WebSocket clients to detect and recover missed events.';
