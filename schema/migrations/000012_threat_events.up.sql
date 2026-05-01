-- SENTINEL — Migration 000012: Threat Events
-- Added: fatalities, actors, sub_event_type, expires_at, country, admin1/2.

CREATE TABLE threat_events (
    id                  uuid                PRIMARY KEY DEFAULT uuid_generate_v4(),
    -- Provenance
    source              threat_source       NOT NULL,
    source_id           text                NOT NULL,
    import_batch_id     uuid,
    source_hash         bytea,
    -- Spatial
    location            geometry(Point, 4326) NOT NULL,
    -- Intelligence fields
    severity            threat_severity     NOT NULL DEFAULT 'medium',
    event_type          text                NOT NULL,
    sub_event_type      text,               -- ACLED: Battles → Armed clash
    description         text,
    fatalities          integer,            -- From ACLED/GTD — primary severity input
    actors              text[],             -- Involved groups/factions
    -- Geographic correlation
    country             text,
    admin1              text,               -- Province/state
    admin2              text,               -- District/county
    -- Temporal
    event_date          date                NOT NULL,
    imported_at         timestamptz         NOT NULL DEFAULT now(),
    expires_at          timestamptz,        -- When this threat assessment decays
    -- Derived spatial fields
    danger_buffer       geometry(Polygon, 4326),
    buffer_radius_m     double precision    NOT NULL DEFAULT 500.0,
    --
    UNIQUE (source, source_id)
);

CREATE INDEX threat_events_location_idx  ON threat_events USING GIST (location);
CREATE INDEX threat_events_buffer_idx    ON threat_events USING GIST (danger_buffer);
CREATE INDEX threat_events_source_idx    ON threat_events (source, event_date);
CREATE INDEX threat_events_batch_idx     ON threat_events (import_batch_id);
CREATE INDEX threat_events_severity_idx  ON threat_events (severity, event_date DESC);
CREATE INDEX threat_events_country_idx   ON threat_events (country, admin1);
CREATE INDEX threat_events_expires_idx   ON threat_events (expires_at) WHERE expires_at IS NOT NULL;

-- No RLS — threat intelligence is shared across all tenants.
GRANT SELECT ON threat_events TO sentinel_api, sentinel_joc, sentinel_worker;
GRANT INSERT, UPDATE ON threat_events TO sentinel_worker;
