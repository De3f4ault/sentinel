-- SENTINEL — Migration 000030: Operations table hardening for 2C
--
-- 1. Make operations.created_by nullable — JWT sub may not be a valid UUID
--    (dev tokens use 'dev-commander-001'). The column is informational,
--    not a security boundary. RLS enforces tenant isolation.
--
-- 2. Add operation_admin_coverage table for Phase 4 threat correlation.
--    Populated when area_of_ops is set via POST /operations/{id}/boundary.
--    Each row maps one operation to one admin district it overlaps.

-- 1. Allow NULL created_by on operations
ALTER TABLE operations ALTER COLUMN created_by DROP NOT NULL;

COMMENT ON COLUMN operations.created_by IS
    'User who created the operation. Nullable: JWT sub may not be a valid UUID in dev.';

-- 2. Operation-admin district coverage table
--    One row per (operation, admin boundary) overlap.
--    Computed by trigger when area_of_ops is updated.
--    Used by Phase 4 threat correlation queries.
CREATE TABLE IF NOT EXISTS operation_admin_coverage (
    operation_id    uuid        NOT NULL REFERENCES operations(id) ON DELETE CASCADE,
    boundary_id     integer     NOT NULL REFERENCES admin_boundaries(id) ON DELETE CASCADE,
    overlap_pct     numeric(5,2),   -- % of operation AO within this boundary
    computed_at     timestamptz NOT NULL DEFAULT now(),

    PRIMARY KEY (operation_id, boundary_id)
);

COMMENT ON TABLE operation_admin_coverage IS
    'Spatial join between operation AOs and admin districts. '
    'Phase 4: correlates threat events (by admin district) with active operations.';

CREATE INDEX IF NOT EXISTS coverage_operation_idx
    ON operation_admin_coverage (operation_id);

-- Enable RLS — coverage inherits classification from parent operation
ALTER TABLE operation_admin_coverage ENABLE ROW LEVEL SECURITY;

CREATE POLICY coverage_tenant_isolation ON operation_admin_coverage
    AS PERMISSIVE FOR ALL
    USING (
        EXISTS (
            SELECT 1 FROM operations o
            WHERE o.id = operation_id
              AND o.tenant_id = current_tenant_id()
        )
    );

GRANT SELECT, INSERT, UPDATE, DELETE ON operation_admin_coverage TO sentinel_api;
GRANT SELECT, INSERT, UPDATE, DELETE ON operation_admin_coverage TO sentinel_daemon;

-- 3. Trigger: recompute coverage when area_of_ops is set
--    Fires on UPDATE of area_of_ops column only.
--    If admin_boundaries table is empty (data not yet loaded),
--    the trigger inserts 0 rows — gracefully deferred to Phase 4.
CREATE OR REPLACE FUNCTION recompute_operation_coverage()
RETURNS trigger AS $$
BEGIN
    -- Only run when area_of_ops actually changed
    IF NEW.area_of_ops IS NOT DISTINCT FROM OLD.area_of_ops THEN
        RETURN NEW;
    END IF;

    -- Clear existing coverage for this operation
    DELETE FROM operation_admin_coverage WHERE operation_id = NEW.id;

    -- Re-insert: one row per admin boundary that overlaps the new AO
    -- If no admin boundary data, this inserts 0 rows (not an error)
    INSERT INTO operation_admin_coverage (operation_id, boundary_id, overlap_pct)
    SELECT
        NEW.id,
        b.id,
        ROUND(
            (ST_Area(ST_Intersection(NEW.area_of_ops, b.boundary)) /
             NULLIF(ST_Area(NEW.area_of_ops), 0) * 100)::numeric,
            2
        )
    FROM admin_boundaries b
    WHERE b.admin_level = 1
      AND ST_Intersects(NEW.area_of_ops, b.boundary);

    RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

GRANT EXECUTE ON FUNCTION recompute_operation_coverage() TO sentinel_api, sentinel_daemon;

-- Attach trigger — fires only on area_of_ops column updates
CREATE TRIGGER operation_coverage_recompute
    AFTER UPDATE OF area_of_ops ON operations
    FOR EACH ROW
    EXECUTE FUNCTION recompute_operation_coverage();

COMMENT ON TRIGGER operation_coverage_recompute ON operations IS
    'Recomputes operation_admin_coverage when AO boundary changes. '
    'Zero rows inserted if admin_boundaries not loaded (Phase 4 prerequisite).';
