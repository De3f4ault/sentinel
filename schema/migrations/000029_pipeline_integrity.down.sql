-- SENTINEL — Migration 000029: Rollback

-- Remove the updated breach trigger function (restores to 000026 version)
-- The trigger binding (asset_positions_geofence_check) stays — it references
-- the function name, which we recreate here to the 000026 state.
CREATE OR REPLACE FUNCTION check_geofence_breach()
RETURNS trigger AS $$
DECLARE
    v_geofence        RECORD;
    v_prev_position   geometry;
    v_was_inside      boolean;
    v_is_inside       boolean;
    v_breach_type     text;
BEGIN
    SELECT position INTO v_prev_position
    FROM asset_positions
    WHERE asset_id = NEW.asset_id
      AND id       != NEW.id
    ORDER BY recorded_at DESC
    LIMIT 1;

    FOR v_geofence IN
        SELECT g.id, g.boundary, g.name, g.zone_type, g.applies_to,
               g.altitude_floor_m, g.altitude_ceiling_m, g.priority
        FROM geofences g
        WHERE g.tenant_id = NEW.tenant_id
          AND g.is_active  = true
          AND (
              array_length(g.applies_to, 1) IS NULL
              OR EXISTS (
                  SELECT 1 FROM assets a
                  WHERE a.id = NEW.asset_id
                    AND a.asset_type = ANY(g.applies_to)
              )
          )
          AND g.boundary && NEW.position
    LOOP
        v_is_inside := ST_Contains(v_geofence.boundary, NEW.position);
        IF NOT v_is_inside THEN
            IF v_prev_position IS NOT NULL AND ST_Contains(v_geofence.boundary, v_prev_position) THEN
                v_breach_type := 'exit';
            ELSE
                CONTINUE;
            END IF;
        ELSE
            IF v_prev_position IS NULL OR NOT ST_Contains(v_geofence.boundary, v_prev_position) THEN
                v_breach_type := 'entry';
            ELSE
                CONTINUE;
            END IF;
        END IF;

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

        INSERT INTO breach_events (
            tenant_id, asset_id, geofence_id, breach_type, asset_position,
            distance_from_boundary_m, speed_at_breach_knots, heading_at_breach_deg, detected_at
        ) VALUES (
            NEW.tenant_id, NEW.asset_id, v_geofence.id, v_breach_type, NEW.position,
            ST_Distance(ST_Transform(NEW.position, 900913), ST_Transform(v_geofence.boundary, 900913)),
            NEW.speed_knots, NEW.course_deg, NEW.recorded_at
        );
    END LOOP;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- Remove the integrity trigger and function
DROP TRIGGER IF EXISTS asset_positions_integrity_check ON asset_positions;
DROP FUNCTION IF EXISTS validate_asset_position();

DELETE FROM schema_migrations WHERE version = '000029';
