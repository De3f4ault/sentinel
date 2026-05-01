-- SENTINEL — Migration 000010: Threat Import Batches
-- Tracks batch threat data imports to prevent per-row trigger explosions
-- and to enable chain-of-custody verification at the batch level.
--
-- DESIGN NOTE:
-- A per-row trigger on threat_events that invalidates routing edges would
-- fire 4,000+ times during an ACLED import. This migration establishes a
-- batch-level tracking table. The Procrastinate import worker:
--   1. Creates a batch row (status = 'importing')
--   2. Upserts threat_events rows, referencing import_batch_id
--   3. Updates batch status = 'imported', sets affected_bbox
--   4. Posts a Procrastinate task: invalidate_routes_for_batch(batch_id)
-- The invalidation worker runs once per batch, not once per event row.

CREATE TYPE import_batch_status AS ENUM (
    'importing',    -- Worker is currently running
    'imported',     -- Rows written; route invalidation not yet run
    'invalidated',  -- Route invalidation complete; NOTIFY sent
    'failed'        -- Import failed; see error_message
);

CREATE TABLE threat_import_batches (
    id              uuid                    PRIMARY KEY DEFAULT uuid_generate_v4(),
    source          threat_source           NOT NULL,
    status          import_batch_status     NOT NULL DEFAULT 'importing',
    affected_bbox   geometry(Polygon, 4326),    -- Bounding box of imported events
    row_count       integer,                -- Number of threat_events rows in this batch
    started_at      timestamptz             NOT NULL DEFAULT now(),
    completed_at    timestamptz,
    error_message   text,
    source_filename text,                   -- Original filename or API query parameters
    source_hash     bytea                   -- sha256 of full source file/response
);

CREATE INDEX threat_import_batches_status_idx ON threat_import_batches (status);
CREATE INDEX threat_import_batches_bbox_idx   ON threat_import_batches USING GIST (affected_bbox);

GRANT SELECT, INSERT, UPDATE ON threat_import_batches TO sentinel_worker;
GRANT SELECT ON threat_import_batches TO sentinel_api, sentinel_joc;

COMMENT ON TABLE threat_import_batches IS
    'One row per batch threat data import. '
    'Route invalidation runs once per batch (not per event row) via Procrastinate. '
    'affected_bbox is used to find routing edges that intersect the new threat data. '
    'Chain of custody: source_hash covers the entire source file for this batch.';
