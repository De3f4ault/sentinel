-- SENTINEL — Migration 000030 rollback

DROP TRIGGER IF EXISTS operation_coverage_recompute ON operations;
DROP FUNCTION IF EXISTS recompute_operation_coverage();
DROP TABLE IF EXISTS operation_admin_coverage;
ALTER TABLE operations ALTER COLUMN created_by SET NOT NULL;
