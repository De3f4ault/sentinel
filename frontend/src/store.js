/**
 * SENTINEL C2 — Shared State Store
 *
 * Single source of truth for all map-layer data stores.
 * All map/* modules import from here — no module imports from another map module.
 * This eliminates circular dependency risk entirely.
 *
 * Stores:
 *   assetStore      — asset_id → GeoJSON Feature (live positions)
 *   geofenceStore   — geofence_id → { id, name, zone_type, geometry, ... }
 *   operationStore  — operation_id → { id, name, type, status, ao_geometry, ... }  (2C)
 *   threatStore     — threat_id → threat event object  (Phase 3)
 */

// ---------------------------------------------------------------------------
// Asset store — populated by map/assets.js
// ---------------------------------------------------------------------------
export const assetStore = new Map()   // asset_id → GeoJSON Feature

// ---------------------------------------------------------------------------
// Geofence store — populated by map/geofences.js
// ---------------------------------------------------------------------------
export const geofenceStore = new Map()   // geofence_id → geofence object

// Breach log — capped at MAX_BREACH_LOG entries, most recent first
export const breachLog = []
export const MAX_BREACH_LOG = 50

// ---------------------------------------------------------------------------
// Operation store — populated by map/operations.js (Phase 2C)
// ---------------------------------------------------------------------------
export const operationStore = new Map()   // operation_id → operation object

// ---------------------------------------------------------------------------
// Threat store — populated by map/threats.js (Phase 3)
// ---------------------------------------------------------------------------
export const threatStore = new Map()   // threat_id → threat event object
