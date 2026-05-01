-- SENTINEL — Migration 000005: Assets and Positions
-- Live asset tracking — vehicles, personnel, UAVs, naval vessels, ADS-B aircraft.

-- ---------------------------------------------------------------------------
-- Asset type and source enums
-- ---------------------------------------------------------------------------

CREATE TYPE asset_type AS ENUM (
    'vehicle',
    'personnel',
    'uav',
    'naval',
    'aircraft'   -- ADS-B tracked aircraft from OpenSky
);

CREATE TYPE asset_source AS ENUM (
    'gps_daemon',  -- C ingestion daemon — hardware or gpsd replay
    'adsb',        -- OpenSky Network ADS-B — Procrastinate worker
    'manual'       -- Manually placed by a commander
);

-- ---------------------------------------------------------------------------
-- Assets table
-- ---------------------------------------------------------------------------

CREATE TABLE assets (
    id              uuid                PRIMARY KEY DEFAULT uuid_generate_v4(),
    tenant_id       uuid                NOT NULL REFERENCES tenants(id),
    name            text                NOT NULL,
    callsign        text,
    asset_type      asset_type          NOT NULL,
    source          asset_source        NOT NULL DEFAULT 'manual',
    classification  classification_level NOT NULL DEFAULT 'UNCLASSIFIED',
    is_active       boolean             NOT NULL DEFAULT true,
    created_at      timestamptz         NOT NULL DEFAULT now(),
    metadata        jsonb               NOT NULL DEFAULT '{}'
);

CREATE INDEX assets_tenant_idx       ON assets (tenant_id);
CREATE INDEX assets_type_tenant_idx  ON assets (asset_type, tenant_id);
CREATE INDEX assets_source_idx       ON assets (source);

ALTER TABLE assets ENABLE ROW LEVEL SECURITY;

CREATE POLICY assets_tenant_isolation ON assets
    AS RESTRICTIVE
    USING (tenant_id = current_tenant_id());

GRANT SELECT, INSERT, UPDATE ON assets TO sentinel_api;
GRANT SELECT ON assets TO sentinel_joc;   -- JOC can read all tenants' assets
GRANT SELECT ON assets TO sentinel_worker;

COMMENT ON COLUMN assets.source IS
    'Distinguishes hardware-tracked assets (gps_daemon), '
    'ADS-B aircraft (adsb), and manually placed markers (manual). '
    'The OpenSky Procrastinate worker writes with source = adsb. '
    'The C daemon writes with source = gps_daemon.';

-- ---------------------------------------------------------------------------
-- Asset positions table (time series)
-- ---------------------------------------------------------------------------
-- Every position is permanently stored. Nothing is ever discarded.
-- Queryable at any time for AAR, forensic analysis, and movement history.

CREATE TABLE asset_positions (
    id              bigserial           PRIMARY KEY,
    asset_id        uuid                NOT NULL REFERENCES assets(id),
    tenant_id       uuid                NOT NULL REFERENCES tenants(id),
    position        geometry(Point, 4326) NOT NULL,  -- WGS84
    altitude_m      double precision,   -- Metres above MSL (NULL if unavailable)
    speed_knots     double precision,   -- Speed over ground (NULL if unavailable)
    course_deg      double precision,   -- True course (NULL if unavailable)
    fix_quality     smallint,           -- GPS fix quality (0=invalid, 1=GPS, 2=DGPS)
    recorded_at     timestamptz         NOT NULL,    -- GPS timestamp (ground truth)
    received_at     timestamptz         NOT NULL DEFAULT now()  -- Server receipt time
);

-- Spatial index for geofence breach queries
CREATE INDEX asset_positions_position_idx
    ON asset_positions USING GIST (position);

-- Time-series index for AAR replay
CREATE INDEX asset_positions_asset_time_idx
    ON asset_positions (asset_id, recorded_at DESC);

-- Tenant index for cross-asset tenant queries
CREATE INDEX asset_positions_tenant_time_idx
    ON asset_positions (tenant_id, recorded_at DESC);

-- No RLS on asset_positions — written by sentinel_daemon (BYPASSRLS).
-- Read access controlled by application — query must always join assets
-- and filter by tenant via the assets table's RLS.
GRANT INSERT ON asset_positions TO sentinel_daemon;
GRANT SELECT, INSERT ON asset_positions TO sentinel_api;
GRANT SELECT ON asset_positions TO sentinel_joc, sentinel_worker;
GRANT USAGE ON SEQUENCE asset_positions_id_seq TO sentinel_daemon, sentinel_api;

COMMENT ON TABLE asset_positions IS
    'Immutable time-series of all asset positions. '
    'Written by the C GPS daemon (sentinel_daemon role, BYPASSRLS). '
    'Every position is retained — no purge, no downsampling. '
    'Used for live map, AAR replay, geofence breach detection, and route deviation analysis.';

COMMENT ON COLUMN asset_positions.recorded_at IS
    'Timestamp from the GPS source — ground truth for AAR ordering. '
    'Not the server clock. The C daemon parses this from the NMEA UTC field.';
