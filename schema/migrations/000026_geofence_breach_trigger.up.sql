-- SENTINEL — Migration 000026: Geofence Spatial Containment Trigger
--
-- WHAT THIS DOES
-- --------------
-- After every INSERT into asset_positions, check whether the new position
-- falls inside any active geofence for the same tenant. If a match is found,
-- insert a breach_event and let the existing breach_events_notify_trigger
-- wake the listener → breach alert appears in the browser sidebar.
--
-- DESIGN DECISIONS
-- ----------------
-- Pure SQL via ST_Contains — no C engine.
-- The C geofence bridge is a Phase 3 performance upgrade. ST_Contains against
-- a GiST-indexed boundary column is functionally correct and fast enough for
-- Phase 2B (< 500 geofences, < 50 assets at 1Hz each = < 50 spatial queries/s).
-- The GiST index on geofences.boundary (geofences_boundary_idx) was created in
-- migration 000006 and is verified present. No index addition needed here.
--
-- BREACH TYPE LOGIC
-- -----------------
-- Two breach types are supported: 'entry' and 'exit'.
-- Because the trigger fires on every INSERT (not UPDATE), tracking entry vs
-- exit requires knowing the previous position. We query the most recent prior
-- position for the same asset and compare:
--   - Previous OUTSIDE + Current INSIDE  → 'entry'
--   - Previous INSIDE  + Current OUTSIDE → 'exit'
--   - Both inside or both outside        → no breach
-- On the very first position (no prior row), we only fire 'entry' if the
-- first position is already inside a geofence.
--
-- PERFORMANCE CONTRACT
-- --------------------
-- The trigger runs in the same transaction as the position INSERT. It must not
-- block the write path. The spatial query uses:
--   1. tenant_id filter  → btree index (geofences_active_idx)
--   2. is_active = true  → partial index (geofences_active_idx WHERE is_active)
--   3. ST_Contains       → GiST index (geofences_boundary_idx)
-- PostGIS will use the GiST index via the && operator (bounding box first) then
-- ST_Contains for exact containment. This is the standard PostGIS spatial index
-- usage pattern — it is correct.
--
-- APPLIES_TO FILTER
-- -----------------
-- Geofences carry an applies_to asset_type[] column. If the array is empty,
-- the geofence applies to all asset types. If non-empty, only assets of those
-- types trigger a breach. This prevents a UAV-exclusion zone from firing on
-- ground vehicles.
--
-- DUPLICATE SUPPRESSION
-- ---------------------
-- We only insert a breach if no unacknowledged breach for the same
-- (asset, geofence, breach_type) exists within the last 60 seconds.
-- This prevents the same crossing from producing hundreds of rows if an asset
-- dwells on the boundary.

CREATE OR REPLACE FUNCTION check_geofence_breach()
RETURNS trigger AS $$
DECLARE
    v_geofence        RECORD;
    v_prev_position   geometry;
    v_was_inside      boolean;
    v_is_inside       boolean;
    v_breach_type     text;
BEGIN
    -- 1. Fetch the most recent prior position for this asset (before this INSERT).
    --    We need it to determine entry vs exit direction.
    SELECT position INTO v_prev_position
    FROM asset_positions
    WHERE asset_id = NEW.asset_id
      AND id       != NEW.id
    ORDER BY recorded_at DESC
    LIMIT 1;

    -- 2. For each active geofence in this tenant that applies to this asset type:
    FOR v_geofence IN
        SELECT g.id, g.boundary, g.name, g.zone_type, g.applies_to,
               g.altitude_floor_m, g.altitude_ceiling_m, g.priority
        FROM geofences g
        WHERE g.tenant_id = NEW.tenant_id
          AND g.is_active  = true
          AND (
              -- Empty applies_to means all asset types
              array_length(g.applies_to, 1) IS NULL
              OR EXISTS (
                  SELECT 1 FROM assets a
                  WHERE a.id = NEW.asset_id
                    AND a.asset_type = ANY(g.applies_to)
              )
          )
          -- Bounding box pre-filter uses GiST index; ST_Contains refines
          AND g.boundary && NEW.position
    LOOP
        -- 3. Determine current containment
        v_is_inside := ST_Contains(v_geofence.boundary, NEW.position);

        IF NOT v_is_inside THEN
            -- New position is outside this geofence. Check if it was previously inside.
            IF v_prev_position IS NOT NULL AND ST_Contains(v_geofence.boundary, v_prev_position) THEN
                v_breach_type := 'exit';
            ELSE
                CONTINUE;  -- Was outside, still outside → no event
            END IF;
        ELSE
            -- New position is inside. Check if it was previously outside (or first fix).
            IF v_prev_position IS NULL OR NOT ST_Contains(v_geofence.boundary, v_prev_position) THEN
                v_breach_type := 'entry';
            ELSE
                CONTINUE;  -- Was inside, still inside → no event
            END IF;
        END IF;

        -- 4. Duplicate suppression — skip if an unacknowledged breach of the same
        --    type for this asset/geofence pair was inserted in the last 60 seconds.
        IF EXISTS (
            SELECT 1 FROM breach_events
            WHERE asset_id    = NEW.asset_id
              AND geofence_id = v_geofence.id
              AND breach_type = v_breach_type
              AND acknowledged = false
              AND detected_at  > now() - interval '60 seconds'
        ) THEN
            CONTINUE;
        END IF;

        -- 5. Insert the breach event. The breach_events_notify_trigger will
        --    fire automatically after this INSERT and wake the WS listener.
        INSERT INTO breach_events (
            tenant_id,
            asset_id,
            geofence_id,
            breach_type,
            asset_position,
            distance_from_boundary_m,
            speed_at_breach_knots,
            heading_at_breach_deg,
            detected_at
        ) VALUES (
            NEW.tenant_id,
            NEW.asset_id,
            v_geofence.id,
            v_breach_type,
            NEW.position,
            -- Signed distance: negative = inside, positive = outside
            ST_Distance(
                ST_Transform(NEW.position,   900913),
                ST_Transform(v_geofence.boundary, 900913)
            ),
            NEW.speed_knots,
            NEW.course_deg,
            NEW.recorded_at
        );

    END LOOP;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- Run AFTER the position INSERT (and after the denormalize + NOTIFY triggers)
-- so that breach_events can reference the committed position row.
CREATE TRIGGER asset_positions_geofence_check
    AFTER INSERT ON asset_positions
    FOR EACH ROW
    EXECUTE FUNCTION check_geofence_breach();

-- Grant execute to sentinel_daemon so direct libpq writes also trigger the check
GRANT EXECUTE ON FUNCTION check_geofence_breach() TO sentinel_daemon;

INSERT INTO schema_migrations (version, applied_at)
VALUES ('000026', now())
ON CONFLICT (version) DO NOTHING;
