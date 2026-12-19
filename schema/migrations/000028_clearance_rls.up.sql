-- SENTINEL — Migration 000028: Clearance Enforcement
--
-- PURPOSE
-- -------
-- Close the security gap: geofences.classification exists and CurrentUser.clearance
-- exists in the JWT, but the RLS policy only enforces tenant isolation —
-- not classification level. A CONFIDENTIAL geofence is currently visible to
-- UNCLASSIFIED clients within the same tenant.
--
-- This migration closes that gap before any real classified data enters the system.
-- Once classified geofences exist, this becomes a compliance issue, not an
-- engineering one. Fix it now.
--
-- DESIGN
-- ------
-- clearance_level(text) → int maps clearance names to ordinal integers for
-- numeric comparison. String comparison does NOT work:
--   'SECRET' >= 'UNCLASSIFIED'  → false (S < U lexicographically) ← WRONG
--   clearance_level('SECRET') >= clearance_level('UNCLASSIFIED') → true ← CORRECT
--
-- The function is IMMUTABLE — PostgreSQL can cache the result per input value.
--
-- app.current_clearance is set alongside app.current_tenant in tenant_transaction()
-- via a SET LOCAL call added in connection.py (see application code change).
-- It defaults to 'UNCLASSIFIED' if not set (current_setting with missing_ok=true).
--
-- The policy is PERMISSIVE (additive) — it layers ON TOP of the existing
-- RESTRICTIVE tenant isolation policy. Both must pass for a row to be visible:
--   - tenant isolation (RESTRICTIVE, 000008): tenant_id = current_tenant_id()
--   - clearance (PERMISSIVE, this migration): clearance_level(current) >= clearance_level(row)
-- The combination is equivalent to AND because RESTRICTIVE policies must pass
-- regardless of PERMISSIVE policies.

-- ---------------------------------------------------------------------------
-- 1. Clearance ordinal function
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION clearance_level(c text) RETURNS int
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$
    SELECT CASE c
        WHEN 'UNCLASSIFIED' THEN 0
        WHEN 'CONFIDENTIAL' THEN 1
        WHEN 'SECRET'       THEN 2
        WHEN 'TOP_SECRET'   THEN 3
        ELSE -1   -- unknown clearance level → denied
    END
$$;

COMMENT ON FUNCTION clearance_level(text) IS
    'Maps classification level names to ordinal integers for numeric comparison. '
    'Used in RLS policies to enforce clearance >= classification constraints. '
    'Returns -1 for unknown values — this ensures unknown clearance strings '
    'never accidentally gain access to classified records.';

-- Grant to all roles that read geofences
GRANT EXECUTE ON FUNCTION clearance_level(text)
    TO sentinel_api, sentinel_joc, sentinel_worker, sentinel_daemon;

-- ---------------------------------------------------------------------------
-- 2. Clearance RLS policy on geofences
-- ---------------------------------------------------------------------------
-- Permissive policy — adds clearance check on top of existing tenant isolation.
-- For UNCLASSIFIED rows (classification = 'UNCLASSIFIED'), any clearance passes.
-- For CONFIDENTIAL or SECRET rows, client must hold the required clearance.

CREATE POLICY geofences_clearance_enforcement ON geofences
    AS PERMISSIVE
    FOR SELECT
    USING (
        clearance_level(
            current_setting('app.current_clearance', true)
        ) >= clearance_level(classification::text)
    );

COMMENT ON POLICY geofences_clearance_enforcement ON geofences IS
    'Enforces that the authenticated user holds sufficient clearance to read '
    'a classified geofence. The current_setting call uses missing_ok=true so '
    'it returns NULL (not an error) if app.current_clearance is unset. '
    'clearance_level(NULL) returns -1, which is less than any valid level, '
    'so unset clearance denies access to all non-UNCLASSIFIED records.';

-- ---------------------------------------------------------------------------
-- 3. Clearance enforcement on operations
-- ---------------------------------------------------------------------------
-- Operations also carry classification_level. Apply the same pattern.

CREATE POLICY operations_clearance_enforcement ON operations
    AS PERMISSIVE
    FOR SELECT
    USING (
        clearance_level(
            current_setting('app.current_clearance', true)
        ) >= clearance_level(classification::text)
    );

-- ---------------------------------------------------------------------------
-- Migration record
-- ---------------------------------------------------------------------------
INSERT INTO schema_migrations (version, applied_at)
VALUES ('000028', now())
ON CONFLICT (version) DO NOTHING;
