-- SENTINEL — Migration 000007: Asset Positions
-- SPLIT from assets migration. Now has:
--   1. RLS policy (closes the tenant data leak)
--   2. TimescaleDB hypertable (time-series partitioning)
--   3. Trigger to update assets.last_position on INSERT

CREATE TABLE asset_positions (
    id              bigint GENERATED ALWAYS AS IDENTITY,
    asset_id        uuid                NOT NULL REFERENCES assets(id),
    tenant_id       uuid                NOT NULL REFERENCES tenants(id),
    position        geometry(Point, 4326) NOT NULL,
    altitude_m      double precision,
    speed_knots     double precision,
    course_deg      double precision,
    fix_quality     smallint,
    recorded_at     timestamptz         NOT NULL,
    received_at     timestamptz         NOT NULL DEFAULT now(),
    -- TimescaleDB requires partitioning column in any unique constraint
    PRIMARY KEY (id, recorded_at)
);

-- Spatial index for geofence breach queries
CREATE INDEX asset_positions_position_idx ON asset_positions USING GIST (position);
-- Time-series index for AAR replay
CREATE INDEX asset_positions_asset_time_idx ON asset_positions (asset_id, recorded_at DESC);
-- Tenant index for cross-asset queries
CREATE INDEX asset_positions_tenant_time_idx ON asset_positions (tenant_id, recorded_at DESC);

-- RLS — closes the security gap identified in the schema audit.
-- sentinel_daemon has BYPASSRLS so write performance is unaffected.
-- sentinel_api reads under RLS — a direct SELECT without JOIN now correctly
-- returns only the current tenant's positions.
ALTER TABLE asset_positions ENABLE ROW LEVEL SECURITY;

CREATE POLICY asset_positions_tenant_isolation ON asset_positions
    AS RESTRICTIVE
    USING (tenant_id = current_tenant_id());

GRANT INSERT ON asset_positions TO sentinel_daemon;
GRANT SELECT, INSERT ON asset_positions TO sentinel_api;
GRANT SELECT ON asset_positions TO sentinel_joc, sentinel_worker;
GRANT USAGE ON SEQUENCE asset_positions_id_seq TO sentinel_daemon, sentinel_api;

-- ---------------------------------------------------------------------------
-- TimescaleDB hypertable — 7-day chunk interval
-- ---------------------------------------------------------------------------
SELECT create_hypertable('asset_positions', 'recorded_at',
    chunk_time_interval => INTERVAL '7 days');

-- ---------------------------------------------------------------------------
-- Trigger: update denormalized fields on assets table
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION update_asset_last_position() RETURNS trigger AS $$
BEGIN
    UPDATE assets SET
        last_position    = NEW.position,
        last_seen_at     = NEW.recorded_at,
        last_speed_knots = NEW.speed_knots,
        last_heading_deg = NEW.course_deg
    WHERE id = NEW.asset_id;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

CREATE TRIGGER asset_positions_update_last
    AFTER INSERT ON asset_positions
    FOR EACH ROW
    EXECUTE FUNCTION update_asset_last_position();
