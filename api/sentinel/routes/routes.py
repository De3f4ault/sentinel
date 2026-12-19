"""
SENTINEL — Route Planning (Phase 2D)

Endpoints:
    POST   /routes/calculate              Compute A* route between two points
    GET    /routes/{id}                   Retrieve a computed route by ID
    GET    /operations/{op_id}/routes     List all routes for an operation
    DELETE /routes/{id}                   Cancel a route (soft-delete)

Design decisions:
    - Algorithm: pgr_astar (not Dijkstra). 1.28M edges in HOA theatre require
      heuristic guidance. A* with geographic heuristic is 60-80% faster on
      sparse road graphs over long distances.

    - Cost model (multiplicative):
        final_cost = base_distance_km
                   × road_class_multiplier   (pre-computed at build-routing)
                   × access_cost_multiplier  (pre-computed at build-routing)
                   × terrain_cost_multiplier (pre-computed at build-routing, SRTM)
                   × threat_penalty          (applied at query time, live data)

    - Threat penalty: 8.0× multiplier on routing_graph edges whose geometry
      intersects an active threat buffer (ST_DWithin). Routes strongly avoid
      threat zones but will traverse them if no alternative exists. Commander
      sees the threat-penalised route and can accept or reject.

    - Nearest-node lookup: finds closest routing_graph_vertices point to the
      from/to coordinates using ST_ClosestPoint + ORDER BY distance LIMIT 1.
      BBox pre-filter on routing_graph before passing to pgr_astar.

    - Route geometry: assembled from routing_graph.geom segments for each
      edge returned by pgr_astar, then stored in active_routes.route_geometry.

    - Route invalidation: handled by the route_channel NOTIFY trigger
      (migration 000031). The WS listener calls _handle_route_notify() on
      threat_events INSERT/UPDATE. Route status → 'invalidated' if the new
      threat buffer intersects the stored route_geometry.

    - Operation association: optional operation_id FK links routes to operations
      for the per-operation route list endpoint.

See docs/ops/theatre_setup.md for OSM schema and cost model reference.
"""

import json
import logging
import uuid as _uuid
from datetime import datetime, timezone

from fastapi import APIRouter, Depends, HTTPException, Request, status
from pydantic import BaseModel, Field

from sentinel.auth.jwt import CurrentUser, get_current_user
from sentinel.db.connection import tenant_transaction

logger = logging.getLogger(__name__)

router = APIRouter(prefix="/routes", tags=["Routes"])

# ---------------------------------------------------------------------------
# A* heuristic constants
# ---------------------------------------------------------------------------

# Route status enum values (migration 000011, route_status type):
#   planned | active | completed | invalidated | aborted
# 'cancelled' does not exist — use 'aborted' for commander-initiated cancellation.
_TERMINAL_STATUSES = {'completed', 'invalidated', 'aborted'}

# pgr_astar heuristic=5 → Euclidean distance (best for geographic graphs)
# factor=1.0 → no global scaling (cost is already in km)
# epsilon=1.0 → pure A* (no relaxation)
_ASTAR_HEURISTIC = 5
_ASTAR_FACTOR    = 1.0
_ASTAR_EPSILON   = 1.0

# Threat penalty multiplier applied at query time to edges intersecting
# an active threat buffer. Commander can still accept a high-cost route.
_THREAT_PENALTY = 8.0

# BBox expansion in degrees around from/to corridor for edge pre-filter.
# 2.0° ≈ 220km — wide enough for any HOA route, tight enough to exclude
# irrelevant edges and keep the pgr_astar search space manageable.
_BBOX_BUFFER_DEG = 2.0


# ---------------------------------------------------------------------------
# Request / response models
# ---------------------------------------------------------------------------

class RouteCalculateRequest(BaseModel):
    from_lng:       float = Field(..., description="Origin longitude (WGS84)")
    from_lat:       float = Field(..., description="Origin latitude (WGS84)")
    to_lng:         float = Field(..., description="Destination longitude (WGS84)")
    to_lat:         float = Field(..., description="Destination latitude (WGS84)")
    operation_id:   str | None = None     # Optional: link route to an operation
    avoid_threats:  bool = True           # Apply threat penalty multiplier
    asset_type:     str | None = None     # For future terrain/vehicle cost tuning


class RouteOut(BaseModel):
    id:               str
    operation_id:     str | None
    from_lng:         float
    from_lat:         float
    to_lng:           float
    to_lat:           float
    distance_km:      float | None
    estimated_time_hr: float | None
    threats_avoided:  int
    avoid_threats:    bool
    status:           str                 # active | invalidated | cancelled
    asset_type:       str | None
    geometry:         dict | None         # GeoJSON LineString
    calculated_at:    str


# ---------------------------------------------------------------------------
# Internal helpers
# ---------------------------------------------------------------------------

def _nearest_node_sql(lng: float, lat: float) -> str:
    """
    SQL subquery returning the nearest routing_graph vertex ID to a point.
    Uses GiST index on routing_graph_vertices.geom.
    """
    return f"""(
        SELECT id FROM routing_graph_vertices
        ORDER BY geom <-> ST_SetSRID(ST_MakePoint({lng}, {lat}), 4326)
        LIMIT 1
    )"""


def _build_edge_sql(
    from_lng: float, from_lat: float,
    to_lng:   float, to_lat:   float,
    avoid_threats: bool,
    tenant_id: str,
) -> str:
    """
    Build the SQL string passed to pgr_astar as the edges query.

    Columns required by pgr_astar:
        id, source, target, cost, reverse_cost, x1, y1, x2, y2

    Cost expression:
        base_distance_km × road_class_multiplier × access_cost_multiplier
        × terrain_cost_multiplier [× threat_penalty if intersects active threat]

    Pre-filters edges to a BBox around the from→to corridor to keep the
    search space tractable on the full 1.28M-edge HOA graph.
    """
    # BBox envelope around the from→to corridor, expanded by BBOX_BUFFER_DEG
    min_lng = min(from_lng, to_lng) - _BBOX_BUFFER_DEG
    max_lng = max(from_lng, to_lng) + _BBOX_BUFFER_DEG
    min_lat = min(from_lat, to_lat) - _BBOX_BUFFER_DEG
    max_lat = max(from_lat, to_lat) + _BBOX_BUFFER_DEG

    bbox = (
        f"ST_MakeEnvelope({min_lng}, {min_lat}, {max_lng}, {max_lat}, 4326)"
    )

    if avoid_threats:
        threat_multiplier = f"""
            CASE WHEN EXISTS (
                SELECT 1 FROM threat_events te
                WHERE (te.expires_at IS NULL OR te.expires_at > now())
                  AND ST_DWithin(rg.geom, te.location, te.buffer_radius_m / 111320.0)
            ) THEN {_THREAT_PENALTY} ELSE 1.0 END
        """
    else:
        threat_multiplier = "1.0"

    return f"""
        SELECT
            rg.id,
            rg.source,
            rg.target,
            rg.cost
                * rg.road_class_multiplier
                * rg.access_cost_multiplier
                * rg.terrain_cost_multiplier
                * ({threat_multiplier})   AS cost,
            CASE WHEN rg.reverse_cost < 0 THEN -1
                 ELSE rg.reverse_cost
                      * rg.road_class_multiplier
                      * rg.access_cost_multiplier
                      * rg.terrain_cost_multiplier
                      * ({threat_multiplier})
            END                           AS reverse_cost,
            rg.x1, rg.y1, rg.x2, rg.y2
        FROM routing_graph rg
        WHERE rg.geom && {bbox}
          AND rg.source IS NOT NULL
          AND rg.target IS NOT NULL
          AND rg.cost > 0
    """


def _row_to_route(row: dict, geometry: dict | None = None) -> RouteOut:
    return RouteOut(
        id=row["id"],
        operation_id=row.get("operation_id"),
        from_lng=row["from_lng"],
        from_lat=row["from_lat"],
        to_lng=row["to_lng"],
        to_lat=row["to_lat"],
        distance_km=row.get("distance_km"),
        estimated_time_hr=row.get("estimated_time_hr"),
        threats_avoided=row.get("threats_avoided") or 0,
        avoid_threats=row.get("avoid_threats", True),
        status=row.get("status", "active"),
        asset_type=row.get("asset_type"),
        geometry=geometry,
        calculated_at=row["calculated_at"].isoformat()
            if hasattr(row.get("calculated_at"), "isoformat")
            else str(row["calculated_at"]),
    )


async def _broadcast_route_event(
    request: Request,
    tenant_id: str,
    route_id: str,
    event: str,
    status: str,
) -> None:
    """Broadcast a route_update WS event to all tenant clients."""
    import time
    manager = request.app.state.ws_manager
    await manager.broadcast_to_tenant(tenant_id, {
        "type":      "route_update",
        "v":         1,
        "seq":       int(time.time() * 1000) % (2**31),
        "tenant_id": tenant_id,
        "ts":        datetime.now(timezone.utc).isoformat(),
        "payload": {
            "route_id": route_id,
            "event":    event,   # calculated | invalidated | cancelled
            "status":   status,
        },
    })


# ---------------------------------------------------------------------------
# Routes
# ---------------------------------------------------------------------------

@router.post("/calculate", response_model=RouteOut, status_code=status.HTTP_201_CREATED)
async def calculate_route(
    body: RouteCalculateRequest,
    request: Request,
    user: CurrentUser = Depends(get_current_user),
):
    """
    Compute an A* road-network route between two WGS84 coordinates.

    Uses pgr_astar on the HOA OSM routing graph (1.28M edges).
    Applies live threat penalty multiplier if avoid_threats=true (default).
    Stores the computed route in active_routes and returns GeoJSON geometry.

    Nearest-node lookup is performed for both origin and destination.
    If no route is found (graph not connected in bbox), returns 422.
    """
    if not user.tenant_id:
        raise HTTPException(status_code=status.HTTP_403_FORBIDDEN)

    # Validate optional UUIDs
    try:
        op_uuid = str(_uuid.UUID(body.operation_id)) if body.operation_id else None
    except (ValueError, AttributeError):
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail=f"Invalid UUID for operation_id: {body.operation_id!r}",
        )

    edge_sql = _build_edge_sql(
        body.from_lng, body.from_lat,
        body.to_lng,   body.to_lat,
        body.avoid_threats,
        user.tenant_id,
    )

    async with tenant_transaction(user.tenant_id, user.user_id, user.clearance) as conn:
        # Step 1: nearest start/end vertex IDs
        start_node = await conn.fetchval(f"""
            SELECT id FROM routing_graph_vertices
            ORDER BY geom <-> ST_SetSRID(ST_MakePoint($1, $2), 4326)
            LIMIT 1
        """, body.from_lng, body.from_lat)

        end_node = await conn.fetchval(f"""
            SELECT id FROM routing_graph_vertices
            ORDER BY geom <-> ST_SetSRID(ST_MakePoint($1, $2), 4326)
            LIMIT 1
        """, body.to_lng, body.to_lat)

        if not start_node or not end_node:
            raise HTTPException(
                status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
                detail="Could not find nearest road network node to from/to coordinates.",
            )

        if start_node == end_node:
            raise HTTPException(
                status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
                detail="Origin and destination resolve to the same road network node.",
            )

        # Step 2: A* route
        astar_rows = await conn.fetch(f"""
            SELECT r.seq, r.edge, r.cost, rg.geom, rg.road_class
            FROM pgr_astar(
                $1,
                $2::bigint,
                $3::bigint,
                directed  := true,
                heuristic := {_ASTAR_HEURISTIC},
                factor    := {_ASTAR_FACTOR},
                epsilon   := {_ASTAR_EPSILON}
            ) r
            LEFT JOIN routing_graph rg ON rg.id = r.edge
            WHERE r.edge > 0
            ORDER BY r.seq
        """, edge_sql, start_node, end_node)

        if not astar_rows:
            raise HTTPException(
                status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
                detail=(
                    "No route found between the given coordinates. "
                    "The road network may not connect these points within the search area."
                ),
            )

        # Step 3: Assemble route geometry from edge segments
        # Collect WKB geometries; merge into a single LineString via ST_LineMerge
        edge_ids = [r["edge"] for r in astar_rows if r["edge"] and r["edge"] > 0]
        total_cost = sum(r["cost"] for r in astar_rows if r["cost"] and r["cost"] > 0)

        merged_geom_json = await conn.fetchval("""
            SELECT ST_AsGeoJSON(ST_LineMerge(ST_Collect(geom)))
            FROM routing_graph
            WHERE id = ANY($1::bigint[])
        """, edge_ids)

        if not merged_geom_json:
            raise HTTPException(
                status_code=status.HTTP_500_INTERNAL_SERVER_ERROR,
                detail="Route computed but geometry assembly failed.",
            )

        route_geom = json.loads(merged_geom_json)

        # Step 4: Count active threats intersecting the route
        threats_avoided = 0
        if body.avoid_threats:
            threats_avoided = await conn.fetchval("""
                SELECT COUNT(DISTINCT te.id)
                FROM threat_events te
                WHERE (te.expires_at IS NULL OR te.expires_at > now())
                  AND ST_DWithin(
                    $1::geometry,
                    te.location,
                    te.buffer_radius_m / 111320.0
                  )
            """, f"SRID=4326;{merged_geom_json}") or 0

        # Step 5: Estimated travel time (assume avg 40 km/h on mixed HOA roads)
        avg_speed_kmh = 40.0
        est_time_hr = round(total_cost / avg_speed_kmh, 3) if total_cost > 0 else None

        # Step 6: Persist to active_routes
        route_id = str(_uuid.uuid4())
        row = await conn.fetchrow("""
            INSERT INTO active_routes (
                id, tenant_id, operation_id,
                from_lng, from_lat, to_lng, to_lat,
                route_geometry, distance_km, estimated_time_hr,
                threats_avoided, avoid_threats, asset_type,
                status, calculated_at
            ) VALUES (
                $1::uuid, current_tenant_id(), $2::uuid,
                $3, $4, $5, $6,
                ST_SetSRID(ST_GeomFromGeoJSON($7), 4326),
                $8, $9, $10, $11, $12,
                'active'::route_status, now()
            )
            RETURNING
                id::text, operation_id::text,
                from_lng, from_lat, to_lng, to_lat,
                distance_km, estimated_time_hr, threats_avoided,
                avoid_threats, asset_type, status::text, calculated_at
        """,
            route_id, op_uuid,
            body.from_lng, body.from_lat, body.to_lng, body.to_lat,
            merged_geom_json,
            round(total_cost, 3),
            est_time_hr,
            int(threats_avoided),
            body.avoid_threats,
            body.asset_type,
        )

    logger.info(
        "[routes] Calculated route %s: %.1f km, %d edges, %d threats avoided",
        route_id, total_cost, len(edge_ids), int(threats_avoided),
    )

    await _broadcast_route_event(
        request=request,
        tenant_id=user.tenant_id,
        route_id=route_id,
        event="calculated",
        status="active",
    )

    return _row_to_route(dict(row), geometry=route_geom)


@router.get("/{route_id}", response_model=RouteOut)
async def get_route(
    route_id: str,
    user: CurrentUser = Depends(get_current_user),
):
    """Retrieve a computed route by ID, including GeoJSON geometry."""
    if not user.tenant_id:
        raise HTTPException(status_code=status.HTTP_403_FORBIDDEN)

    async with tenant_transaction(user.tenant_id, user.user_id, user.clearance) as conn:
        row = await conn.fetchrow("""
            SELECT
                id::text, operation_id::text,
                from_lng, from_lat, to_lng, to_lat,
                distance_km, estimated_time_hr, threats_avoided,
                avoid_threats, asset_type, status, calculated_at,
                ST_AsGeoJSON(route_geometry) AS geometry
            FROM active_routes
            WHERE id            = $1::uuid
              AND tenant_id     = current_tenant_id()
        """, route_id)

    if not row:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Route not found.")

    geom = json.loads(row["geometry"]) if row["geometry"] else None
    return _row_to_route(dict(row), geometry=geom)


@router.delete("/{route_id}", status_code=status.HTTP_204_NO_CONTENT)
async def cancel_route(
    route_id: str,
    request: Request,
    user: CurrentUser = Depends(get_current_user),
):
    """Cancel a route (soft-delete — sets status = 'cancelled')."""
    if not user.tenant_id:
        raise HTTPException(status_code=status.HTTP_403_FORBIDDEN)

    async with tenant_transaction(user.tenant_id, user.user_id, user.clearance) as conn:
        updated = await conn.fetchval("""
            UPDATE active_routes
               SET status = 'aborted'::route_status,
                   invalidated_at = now()
             WHERE id        = $1::uuid
               AND tenant_id = current_tenant_id()
               AND status    NOT IN ('invalidated'::route_status,
                                     'aborted'::route_status,
                                     'completed'::route_status)
            RETURNING id
        """, route_id)

    if not updated:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Route not found or already in terminal state.",
        )

    await _broadcast_route_event(
        request=request,
        tenant_id=user.tenant_id,
        route_id=route_id,
        event="cancelled",
        status="aborted",
    )


# ---------------------------------------------------------------------------
# Operation-scoped route list — registered on the operations router prefix
# but defined here to keep routing logic colocated.
# Mounted in app.py as: app.include_router(routes_op_router)
# ---------------------------------------------------------------------------

op_routes_router = APIRouter(prefix="/operations", tags=["Routes"])


@op_routes_router.get("/{operation_id}/routes", response_model=list[RouteOut])
async def list_operation_routes(
    operation_id: str,
    user: CurrentUser = Depends(get_current_user),
):
    """List all routes associated with a given operation (all statuses)."""
    if not user.tenant_id:
        raise HTTPException(status_code=status.HTTP_403_FORBIDDEN)

    async with tenant_transaction(user.tenant_id, user.user_id, user.clearance) as conn:
        rows = await conn.fetch("""
            SELECT
                id::text, operation_id::text,
                from_lng, from_lat, to_lng, to_lat,
                distance_km, estimated_time_hr, threats_avoided,
                avoid_threats, asset_type, status, calculated_at
            FROM active_routes
            WHERE operation_id  = $1::uuid
              AND tenant_id     = current_tenant_id()
            ORDER BY calculated_at DESC
        """, operation_id)

    # Geometry omitted from list — fetch individual route for full GeoJSON
    return [_row_to_route(dict(r)) for r in rows]
