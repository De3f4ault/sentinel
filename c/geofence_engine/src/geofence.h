/**
 * geofence.h — Public API for the SENTINEL geofence breach engine.
 *
 * This header defines the interface exposed to Python via ctypes.
 * Every function, struct, and enum here is part of the ABI contract.
 * Changes here require corresponding updates to:
 *   api/sentinel/bridge/geofence.py
 *
 * Design constraints:
 *   - All coordinate input is WGS84 decimal degrees.
 *   - The library is stateless — no global mutable state.
 *   - All functions are re-entrant and safe to call from multiple threads.
 *   - No dynamic allocation in the hot path — callers provide all buffers.
 *   - No GC, no runtime, no external dependencies beyond libm.
 *
 * Calling convention: cdecl (default C, compatible with ctypes defaults).
 *
 * Thread safety: All exported functions are re-entrant.
 * The library maintains no global mutable state.
 */

#ifndef SENTINEL_GEOFENCE_H
#define SENTINEL_GEOFENCE_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/* -------------------------------------------------------------------------
 * Types
 * ---------------------------------------------------------------------- */

/**
 * A single WGS84 coordinate pair.
 * Matches the memory layout Python ctypes expects for a Structure with
 * two c_double fields in declaration order.
 */
typedef struct {
    double lon; /* Longitude — decimal degrees, -180.0 to 180.0 */
    double lat; /* Latitude  — decimal degrees,  -90.0 to  90.0 */
} sentinel_point_t;

/**
 * A polygon geofence zone defined by a ring of vertices.
 * The ring is closed — first vertex equals last vertex — consistent
 * with PostGIS / WKT convention.
 *
 * Memory owned by caller. The library never frees or reallocates.
 */
typedef struct {
    uint64_t         zone_id;     /* Opaque zone identifier */
    sentinel_point_t *vertices;   /* Caller-allocated vertex array */
    size_t           vertex_count;/* Number of vertices (including closing vertex) */
} sentinel_zone_t;

/**
 * Breach detection result.
 * Populated by sentinel_check_breach() when a breach is detected.
 */
typedef struct {
    uint64_t zone_id;             /* Which zone was breached */
    int      breach_type;         /* SENTINEL_BREACH_ENTRY or SENTINEL_BREACH_EXIT */
    double   asset_lon;           /* Asset longitude at breach detection */
    double   asset_lat;           /* Asset latitude at breach detection */
} sentinel_breach_result_t;

/* -------------------------------------------------------------------------
 * Constants
 * ---------------------------------------------------------------------- */

#define SENTINEL_OK            0  /* No breach detected */
#define SENTINEL_BREACH        1  /* Breach detected — result populated */
#define SENTINEL_ERR_INVALID  -1  /* Invalid input — null pointer, bad coordinates */
#define SENTINEL_ERR_DEGENERATE -2 /* Degenerate polygon (< 3 non-closing vertices) */

#define SENTINEL_BREACH_ENTRY  0  /* Asset entered the zone */
#define SENTINEL_BREACH_EXIT   1  /* Asset exited the zone */

/* -------------------------------------------------------------------------
 * Functions
 * ---------------------------------------------------------------------- */

/**
 * sentinel_check_breach — Test whether a point breaches any zone.
 *
 * Tests `point` against each zone in `zones`. On the first breach detected,
 * populates `result` and returns SENTINEL_BREACH. If no breach, returns
 * SENTINEL_OK. Checks zones in order; returns on first match.
 *
 * The `prev_states` array tracks whether each zone was previously breached.
 * This enables entry/exit detection: if prev_state[i] is 0 and the point
 * is inside zone[i], it is an ENTRY. If prev_state[i] is 1 and the point
 * is outside zone[i], it is an EXIT.
 *
 * The caller is responsible for maintaining prev_states across calls for
 * the same asset. One prev_states array per tracked asset.
 *
 * @param point       The asset's current position.
 * @param zones       Array of zone definitions.
 * @param zone_count  Number of zones in the array.
 * @param prev_states Array of zone_count uint8_t values (0=outside, 1=inside).
 *                    Updated in-place on each call.
 * @param result      Populated on SENTINEL_BREACH. May be NULL if caller
 *                    only needs the return code.
 * @return            SENTINEL_OK, SENTINEL_BREACH, or SENTINEL_ERR_*.
 *
 * Complexity: O(zone_count * max_vertices_per_zone) — ray casting algorithm.
 * Worst-case timing at 10,000 vertices: see c/geofence_engine/test/bench.c.
 */
int sentinel_check_breach(
    const sentinel_point_t      *point,
    const sentinel_zone_t       *zones,
    size_t                       zone_count,
    uint8_t                     *prev_states,
    sentinel_breach_result_t    *result
);

/**
 * sentinel_point_in_polygon — Test whether a point is inside a polygon.
 *
 * Ray casting algorithm. Handles non-convex polygons. Does not handle
 * self-intersecting polygons — caller must ensure valid input.
 *
 * @param point         The point to test.
 * @param vertices      The polygon vertex ring (closed — first == last).
 * @param vertex_count  Number of vertices including the closing vertex.
 * @return              1 if inside, 0 if outside, SENTINEL_ERR_* on error.
 */
int sentinel_point_in_polygon(
    const sentinel_point_t *point,
    const sentinel_point_t *vertices,
    size_t                  vertex_count
);

/**
 * sentinel_version — Return the library version string.
 *
 * Used by the Python ctypes bridge to verify ABI compatibility at startup.
 * Returns a pointer to a static string — do not free.
 *
 * @return "SENTINEL_GEOFENCE_1_0"
 */
const char *sentinel_version(void);

#ifdef __cplusplus
}
#endif

#endif /* SENTINEL_GEOFENCE_H */
