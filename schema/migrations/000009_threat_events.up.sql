-- SENTINEL — Migration 000009: Threat Events
-- Unified threat intelligence model — ACLED, GTD, UNOSAT in one table.
-- Every row traces back to a specific import batch and source record.

CREATE TYPE threat_source AS ENUM (
    'acled',    -- Armed Conflict Location & Event Data
    'gtd',      -- Global Terrorism Database
    'unosat',   -- UNOSAT/UNITAR crisis assessments
    'manual'    -- Commander-entered threat intelligence
);

CREATE TYPE threat_severity AS ENUM (
    'low',
    'medium',
    'high',
    'critical'
);

CREATE TABLE threat_events (
    id                  uuid                PRIMARY KEY DEFAULT uuid_generate_v4(),
    -- Provenance — every threat traces back to its source
    source              threat_source       NOT NULL,
    source_id           text                NOT NULL,   -- Original record ID in source dataset
    import_batch_id     uuid,               -- References threat_import_batches(id)
    source_hash         bytea,              -- sha256 of raw source record — chain of custody
    -- Spatial
    location            geometry(Point, 4326) NOT NULL,
    -- Classification
    severity            threat_severity     NOT NULL DEFAULT 'medium',
    event_type          text                NOT NULL,   -- Source-specific event type string
    description         text,
    -- Temporal
    event_date          date                NOT NULL,   -- Date of original incident
    imported_at         timestamptz         NOT NULL DEFAULT now(),
    -- Derived spatial fields (computed at import time)
    danger_buffer       geometry(Polygon, 4326),  -- ST_Buffer(location, radius_m)
    buffer_radius_m     double precision    NOT NULL DEFAULT 500.0,
    -- Uniqueness: one row per source record per import
    UNIQUE (source, source_id)
);

CREATE INDEX threat_events_location_idx     ON threat_events USING GIST (location);
CREATE INDEX threat_events_buffer_idx       ON threat_events USING GIST (danger_buffer);
CREATE INDEX threat_events_source_idx       ON threat_events (source, event_date);
CREATE INDEX threat_events_batch_idx        ON threat_events (import_batch_id);
CREATE INDEX threat_events_severity_idx     ON threat_events (severity, event_date DESC);

-- No tenant_id on threat events — the threat layer is shared across tenants.
-- All tenants see all threat intelligence. JOC and commanders see the same picture.
-- This is a deliberate design decision: threat data is not operationally sensitive
-- in the way that asset positions and routes are.
-- If classified threat intelligence is required, add tenant_id + RLS in a later phase.

GRANT SELECT ON threat_events TO sentinel_api, sentinel_joc, sentinel_worker;
GRANT INSERT, UPDATE ON threat_events TO sentinel_worker;

COMMENT ON TABLE threat_events IS
    'Unified threat intelligence from ACLED, GTD, UNOSAT, and manual entries. '
    'One canonical schema. Multiple normalisation workers (one per source). '
    'source_id + source is unique — upsert on re-import is safe. '
    'danger_buffer is pre-computed at import time for fast spatial queries. '
    'See workers/sentinel_workers/tasks/acled_import.py and gtd_import.py.';

COMMENT ON COLUMN threat_events.source_hash IS
    'sha256 of the raw source record as received. '
    'Enables chain-of-custody verification: any threat zone can be '
    'traced back to the exact source data that produced it.';

COMMENT ON COLUMN threat_events.danger_buffer IS
    'Pre-computed danger zone polygon. '
    'ST_Buffer(location, buffer_radius_m) in Web Mercator, reprojected to WGS84. '
    'Overlapping buffers are handled at query time by the heatmap worker. '
    'Updated if severity or buffer_radius_m changes on re-import.';
