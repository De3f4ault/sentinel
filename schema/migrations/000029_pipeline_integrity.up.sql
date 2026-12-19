-- SENTINEL — Migration 000029: Pipeline Integrity
--
-- PURPOSE
-- -------
-- Install a BEFORE INSERT trigger on asset_positions that rejects corrupt
-- data before it enters the table. This gate must exist before Phase 3
-- connects live AIS and ADS-B feeds — those feeds produce dirty data on day one.
--
-- Also update the geofence breach trigger (000026) to populate the denormalized
-- context columns added in 000027 (asset_callsign, geofence_name, admin_district,
-- admin_country_code). This makes breach_events self-describing for Phase 5 AAR.
--
-- POSITION INTEGRITY RULES
-- -------------------------
-- 1. Velocity check — reject if distance/elapsed exceeds 900 km/hr.
--    Generous ceiling: supersonic combat aircraft cruise at ~800 km/hr.
--    This catches corrupt data (teleporting assets), not real fast-movers.
--    First position (no prior row) skips the check — no reference point.
--
-- 2. Duplicate check — reject if same (asset_id, recorded_at) already exists
--    within ±1 second. Prevents feed reconnections from double-inserting.
--    Uses recorded_at (device time), not received_at (server time).
--
-- 3. Future timestamp check — reject if recorded_at is more than 5 minutes
--    in the future. Catches device clock drift and synthetic feed mistakes.
--
-- NOTE ON TIMESCALEDB
-- -------------------
-- asset_positions is a TimescaleDB hypertable (created in 000007).
-- BEFORE INSERT triggers on hypertables require TimescaleDB >= 2.0 and are
-- supported for row-level triggers. This trigger is compatible.
--
-- BREACH TRIGGER UPDATE
-- ---------------------
-- The updated check_geofence_breach() function replaces the version from 000026.
-- OR REPLACE ensures no drop/recreate cycle — the trigger binding stays intact.

-- ---------------------------------------------------------------------------
-- 1. Position pipeline integrity trigger
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION validate_asset_position() RETURNS trigger AS $$
DECLARE
    v_prev_position   geometry;
    v_prev_recorded   timestamptz;
    v_distance_m      double precision;
    v_elapsed_s       double precision;
    v_speed_kmh       double precision;
    v_max_speed_kmh   CONSTANT double precision := 900.0;
    v_max_future_s    CONSTANT double precision := 300.0;  -- 5 minutes
BEGIN
    -- Rule 3: Future timestamp check
    IF NEW.recorded_at > (now() + (v_max_future_s || ' seconds')::interval) THEN
        RAISE WARNING '[sentinel] Rejected position for asset % — recorded_at % is % seconds in the future',
            NEW.asset_id, NEW.recorded_at,
            round(EXTRACT(EPOCH FROM (NEW.recorded_at - now()))::numeric, 1);
        RETURN NULL;  -- silently drop, do not raise exception (feed reliability)
    END IF;

    -- Rule 2: Duplicate check — same asset + recorded_at within ±1 second
    IF EXISTS (
        SELECT 1 FROM asset_positions
        WHERE asset_id   = NEW.asset_id
          AND recorded_at BETWEEN (NEW.recorded_at - interval '1 second')
                               AND (NEW.recorded_at + interval '1 second')
        LIMIT 1
    ) THEN
        RAISE DEBUG '[sentinel] Duplicate position rejected for asset % at %',
            NEW.asset_id, NEW.recorded_at;
        RETURN NULL;
    END IF;

    -- Rule 1: Velocity check — requires a prior position
    SELECT position, recorded_at
    INTO v_prev_position, v_prev_recorded
    FROM asset_positions
    WHERE asset_id = NEW.asset_id
    ORDER BY recorded_at DESC
    LIMIT 1;

    IF v_prev_position IS NOT NULL THEN
        v_distance_m := ST_Distance(
            ST_Transform(NEW.position, 900913),
            ST_Transform(v_prev_position, 900913)
        );
        v_elapsed_s := EXTRACT(EPOCH FROM (NEW.recorded_at - v_prev_recorded));

        -- Only check if elapsed time is positive (skip out-of-order inserts)
        IF v_elapsed_s > 0 THEN
            v_speed_kmh := (v_distance_m / v_elapsed_s) * 3.6;  -- m/s → km/hr

            IF v_speed_kmh > v_max_speed_kmh THEN
                RAISE WARNING '[sentinel] Velocity violation for asset % — % km/hr (max %). Distance: %m in %s. Dropping.',
                    NEW.asset_id,
                    round(v_speed_kmh::numeric),
                    round(v_max_speed_kmh::numeric),
                    round(v_distance_m::numeric),
                    round(v_elapsed_s::numeric, 1);
                RETURN NULL;  -- silently drop
            END IF;
        END IF;
    END IF;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- Install BEFORE INSERT trigger — fires before the row is stored
-- BEFORE trigger returning NULL discards the row entirely.
CREATE TRIGGER asset_positions_integrity_check
    BEFORE INSERT ON asset_positions
    FOR EACH ROW
    EXECUTE FUNCTION validate_asset_position();

-- Grant execute to all roles that can insert positions
GRANT EXECUTE ON FUNCTION validate_asset_position()
    TO sentinel_daemon, sentinel_api;

COMMENT ON FUNCTION validate_asset_position() IS
    'BEFORE INSERT gate on asset_positions. Rejects: future timestamps (>5min), '
    'duplicate (asset_id, recorded_at) within 1s, and velocity violations (>900 km/hr). '
    'Returns NULL to silently drop invalid rows — does not raise exceptions so '
    'a single corrupt AIS packet does not abort an entire feed batch.';

-- ---------------------------------------------------------------------------
-- 2. Updated breach trigger — populates denormalized context columns
-- ---------------------------------------------------------------------------
-- Replaces the function from 000026. OR REPLACE — trigger binding unchanged.
-- New: populates asset_callsign, geofence_name, admin_district, admin_country_code.

CREATE OR REPLACE FUNCTION check_geofence_breach()
RETURNS trigger AS $$
DECLARE
    v_geofence            RECORD;
    v_prev_position       geometry;
    v_was_inside          boolean;
    v_is_inside           boolean;
    v_breach_type         text;
    v_asset_callsign      text;
    v_admin_district      text;
    v_admin_country_code  text;
BEGIN
    -- 1. Fetch the most recent prior position for this asset.
    SELECT position INTO v_prev_position
    FROM asset_positions
    WHERE asset_id  = NEW.asset_id
      AND id       != NEW.id
    ORDER BY recorded_at DESC
    LIMIT 1;

    -- 2. Resolve asset callsign once (used in all breach inserts for this row)
    SELECT COALESCE(callsign, name, id::text)
    INTO v_asset_callsign
    FROM assets
    WHERE id = NEW.asset_id;

    -- 3. For each active geofence in this tenant that applies to this asset type:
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
        -- 4. Determine current containment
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

        -- 5. Duplicate suppression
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

        -- 6. Reverse geocode — find admin district at breach position
        --    Single point-in-polygon lookup against admin_boundaries.
        --    Graceful: if no boundary data, both fields remain NULL.
        SELECT b.name_1, b.iso_code
        INTO v_admin_district, v_admin_country_code
        FROM admin_boundaries b
        WHERE ST_Within(NEW.position, b.boundary)
          AND b.admin_level = 1  -- district / region level
        ORDER BY b.admin_level DESC
        LIMIT 1;

        -- 7. Insert the enriched breach event
        INSERT INTO breach_events (
            tenant_id,
            asset_id,
            geofence_id,
            breach_type,
            asset_position,
            distance_from_boundary_m,
            speed_at_breach_knots,
            heading_at_breach_deg,
            detected_at,
            -- Phase 2C+ denormalized context columns (from 000027)
            asset_callsign,
            geofence_name,
            admin_district,
            admin_country_code
        ) VALUES (
            NEW.tenant_id,
            NEW.asset_id,
            v_geofence.id,
            v_breach_type,
            NEW.position,
            ST_Distance(
                ST_Transform(NEW.position,        900913),
                ST_Transform(v_geofence.boundary, 900913)
            ),
            NEW.speed_knots,
            NEW.course_deg,
            NEW.recorded_at,
            v_asset_callsign,
            v_geofence.name,
            v_admin_district,
            v_admin_country_code
        );

    END LOOP;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- Trigger binding already exists from 000026 — no CREATE TRIGGER needed.
-- OR REPLACE on the function is sufficient; the trigger continues pointing
-- to the same function name.

GRANT EXECUTE ON FUNCTION check_geofence_breach() TO sentinel_daemon;

-- ---------------------------------------------------------------------------
-- Migration record
-- ---------------------------------------------------------------------------
INSERT INTO schema_migrations (version, applied_at)
VALUES ('000029', now())
ON CONFLICT (version) DO NOTHING;
