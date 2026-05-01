ALTER TABLE threat_events DROP CONSTRAINT IF EXISTS threat_events_import_batch_fk;
DROP TABLE IF EXISTS threat_import_batches CASCADE;
