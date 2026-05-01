-- SENTINEL — Migration 000013: Threat Import Batches

CREATE TABLE threat_import_batches (
    id              uuid                    PRIMARY KEY DEFAULT uuid_generate_v4(),
    source          threat_source           NOT NULL,
    status          import_batch_status     NOT NULL DEFAULT 'importing',
    affected_bbox   geometry(Polygon, 4326),
    row_count       integer,
    started_at      timestamptz             NOT NULL DEFAULT now(),
    completed_at    timestamptz,
    error_message   text,
    source_filename text,
    source_hash     bytea
);

CREATE INDEX threat_import_batches_status_idx ON threat_import_batches (status);
CREATE INDEX threat_import_batches_bbox_idx   ON threat_import_batches USING GIST (affected_bbox);

GRANT SELECT, INSERT, UPDATE ON threat_import_batches TO sentinel_worker;
GRANT SELECT ON threat_import_batches TO sentinel_api, sentinel_joc;

-- FK added here because threat_events (000012) is created before this table (000013)
ALTER TABLE threat_events
    ADD CONSTRAINT threat_events_import_batch_fk
    FOREIGN KEY (import_batch_id) REFERENCES threat_import_batches(id);
