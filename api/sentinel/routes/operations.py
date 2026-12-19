"""
SENTINEL — Operations routes (Phase 2C)

Endpoint structure — four distinct endpoints, not one fat creation route:

    POST   /operations                    Create with planning metadata, no geometry
    GET    /operations                    List operations for tenant (filter by status/type)
    GET    /operations/{id}               Full OPORD detail with AO geometry
    POST   /operations/{id}/boundary      Set or replace the AO polygon (triggers coverage)
    PATCH  /operations/{id}/status        Lifecycle transition (planning→active→complete etc.)
    POST   /operations/{id}/assets        Assign an asset to this operation
    DELETE /operations/{id}/assets/{aid}  Remove asset (sets removed_at, not hard delete)

Design decisions:
    - Creation and boundary are separate endpoints because the coverage table
      (migration 000030) must be computed from boundary writes, not creation.
      The trigger fires on UPDATE operations SET area_of_ops = $1, not on INSERT.
      This is explicit, not implied by optional geometry in the creation body.

    - Status transitions are validated in _validate_status_transition() before
      the UPDATE query runs. Business logic lives in the route, not in the DB.
      The DB enforces the enum; the route enforces the allowed state machine.

    - asset assignment writes to operation_assets, not to the assets table.
      removed_at = NULL means currently assigned. removed_at = now() means
      removed. No hard deletes — AAR needs full assignment history.

    - All handlers use tenant_transaction(user.clearance) so the clearance RLS
      policy (migration 000028) enforces classification-level access automatically.
      An UNCLASSIFIED client cannot read a CONFIDENTIAL operation.

WebSocket envelope for operation updates (operation_update message type):
    {
        "type":      "operation_update",
        "v":         1,
        "seq":       <monotonic int>,
        "tenant_id": "<uuid>",
        "ts":        "<ISO-8601>",
        "payload": {
            "operation_id": "<uuid>",
            "name":         "IRON CURTAIN",
            "status":       "active",
            "type":         "cordon",
            "event":        "status_changed"   # status_changed | asset_assigned | boundary_updated
        }
    }
    The 'event' field in payload tells the frontend handler what changed,
    so operations.js can update only the relevant UI element.

See docs/architecture/asyncpg_patterns.md for query patterns.
"""

import json
import uuid as _uuid
from datetime import datetime, timezone

from fastapi import APIRouter, Depends, HTTPException, Request, status
from pydantic import BaseModel, Field

from sentinel.auth.jwt import CurrentUser, get_current_user
from sentinel.db.connection import tenant_transaction

router = APIRouter(prefix="/operations", tags=["Operations"])


# ---------------------------------------------------------------------------
# Allowed enum values — mirrored from migration 000027
# ---------------------------------------------------------------------------

_VALID_TYPES = {
    "patrol", "observation", "cordon", "transit",
    "isr", "qrf", "logistics", "checkpoint", "humanitarian", "other",
}

_VALID_CLASSIFICATIONS = {
    "UNCLASSIFIED", "CONFIDENTIAL", "SECRET", "TOP_SECRET",
}

# ---------------------------------------------------------------------------
# Status transition state machine
# ---------------------------------------------------------------------------
# Defined here as explicit business logic — not in the database.
# The DB enforces the operation_status enum; this enforces the allowed graph.
#
#   planning  → active | cancelled
#   active    → completed | cancelled
#   completed → (terminal — no transitions out)
#   cancelled → (terminal — no transitions out)
#
_VALID_TRANSITIONS: dict[str, set[str]] = {
    "planning":  {"active", "cancelled"},
    "active":    {"completed", "cancelled"},
    "completed": set(),   # terminal
    "cancelled": set(),   # terminal
}


def _validate_status_transition(current: str, proposed: str) -> None:
    """
    Raise HTTPException(422) if the proposed status transition is not allowed.

    Called by PATCH /operations/{id}/status before the UPDATE query runs.
    Keeps business logic explicit and testable without a database round-trip.

    Allowed transitions:
        planning  → active, cancelled
        active    → completed, cancelled
        completed → (terminal)
        cancelled → (terminal)
    """
    allowed = _VALID_TRANSITIONS.get(current, set())
    if proposed not in allowed:
        if not allowed:
            raise HTTPException(
                status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
                detail=(
                    f"Operation status '{current}' is terminal. "
                    "No further transitions are allowed."
                ),
            )
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail=(
                f"Cannot transition from '{current}' to '{proposed}'. "
                f"Allowed transitions from '{current}': "
                f"{', '.join(sorted(allowed))}."
            ),
        )


def _parse_uuid(value: str, field: str = "id") -> str:
    """Validate a UUID string. Raises 422 on invalid input."""
    try:
        return str(_uuid.UUID(value))
    except (ValueError, AttributeError):
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail=f"Invalid UUID for field '{field}': {value!r}",
        )


# ---------------------------------------------------------------------------
# Request / response models
# ---------------------------------------------------------------------------

class OperationCreate(BaseModel):
    name:           str
    code:           str = Field(..., description="Short operation code, e.g. 'IRONSHIELD'")
    type:           str = Field(..., description="patrol | observation | cordon | transit | isr | qrf | logistics | checkpoint | humanitarian | other")
    classification: str = Field("UNCLASSIFIED", description="UNCLASSIFIED | CONFIDENTIAL | SECRET | TOP_SECRET")
    commander_id:   str | None = None   # UUID of the commanding user
    planned_start:  str | None = None   # ISO-8601
    planned_end:    str | None = None   # ISO-8601
    objectives:     str | None = None
    metadata:       dict = {}


class BoundarySet(BaseModel):
    """GeoJSON Polygon coordinates for the Area of Operations."""
    # Exterior ring of a GeoJSON Polygon: [[lon, lat], ...]
    # Must be closed (first == last coordinate pair), at least 4 pairs.
    coordinates: list[list[float]]


class StatusTransition(BaseModel):
    status: str = Field(..., description="Target status for the transition")


class AssetAssign(BaseModel):
    asset_id: str   # UUID


class OperationOut(BaseModel):
    id:             str
    name:           str
    code:           str
    type:           str
    status:         str
    classification: str
    commander_id:   str | None
    area_of_ops:    dict | None     # GeoJSON Polygon, None until boundary is set
    planned_start:  str | None
    planned_end:    str | None
    actual_start:   str | None
    actual_end:     str | None
    objectives:     str | None
    asset_count:    int             # current assigned (removed_at IS NULL)
    created_at:     str
    updated_at:     str


class OperationAssetOut(BaseModel):
    operation_id: str
    asset_id:     str
    asset_name:   str
    callsign:     str | None
    asset_type:   str
    assigned_at:  str
    removed_at:   str | None


# ---------------------------------------------------------------------------
# Internal helpers
# ---------------------------------------------------------------------------

def _row_to_operation(row: dict) -> OperationOut:
    return OperationOut(
        id=row["id"],
        name=row["name"],
        code=row["code"],
        type=row["type"],
        status=row["status"],
        classification=row["classification"],
        commander_id=row["commander_id"],
        area_of_ops=json.loads(row["area_of_ops"]) if row["area_of_ops"] else None,
        planned_start=row["planned_start"].isoformat() if row["planned_start"] else None,
        planned_end=row["planned_end"].isoformat() if row["planned_end"] else None,
        actual_start=row["actual_start"].isoformat() if row["actual_start"] else None,
        actual_end=row["actual_end"].isoformat() if row["actual_end"] else None,
        objectives=row["objectives"],
        asset_count=row["asset_count"],
        created_at=row["created_at"].isoformat(),
        updated_at=row["updated_at"].isoformat(),
    )


async def _broadcast_operation_update(
    request: Request,
    tenant_id: str,
    operation_id: str,
    name: str,
    op_status: str,
    op_type: str,
    event: str,
) -> None:
    """
    Broadcast operation_update WebSocket message to all connected clients
    for this tenant. Fire-and-forget — errors are logged but do not fail the request.

    envelope follows the monotonic standard:
        type / v / seq / tenant_id / ts / payload
    The seq counter is managed by the WebSocket manager.
    """
    ws_manager = request.app.state.ws_manager
    await ws_manager.broadcast_to_tenant(
        tenant_id=tenant_id,
        message={
            "type":      "operation_update",
            "v":         1,
            "tenant_id": tenant_id,
            "ts":        datetime.now(timezone.utc).isoformat(),
            "payload": {
                "operation_id": operation_id,
                "name":         name,
                "status":       op_status,
                "type":         op_type,
                "event":        event,
            },
        },
    )


# ---------------------------------------------------------------------------
# Routes
# ---------------------------------------------------------------------------

@router.get("", response_model=list[OperationOut])
async def list_operations(
    op_status: str | None = None,   # ?status=active
    op_type:   str | None = None,   # ?type=patrol
    user: CurrentUser = Depends(get_current_user),
):
    """
    List operations for the authenticated tenant.

    Optional filters:
        ?status=active          — filter by operation_status
        ?type=patrol            — filter by operation_type

    Clearance RLS (migration 000028) automatically hides CONFIDENTIAL+ operations
    from UNCLASSIFIED clients. No explicit filter needed here.
    """
    if not user.tenant_id:
        raise HTTPException(status_code=status.HTTP_403_FORBIDDEN)

    # Build optional WHERE clauses
    conditions = ["o.tenant_id = current_tenant_id()"]
    params: list = []
    p = 1

    if op_status:
        conditions.append(f"o.status = ${p}::operation_status")
        params.append(op_status)
        p += 1
    if op_type:
        conditions.append(f"o.type = ${p}::operation_type")
        params.append(op_type)
        p += 1

    where = " AND ".join(conditions)

    async with tenant_transaction(user.tenant_id, user.user_id, user.clearance) as conn:
        rows = await conn.fetch(
            f"""
            SELECT
                o.id::text,
                o.name,
                o.code,
                o.type::text,
                o.status::text,
                o.classification::text,
                o.commander_id::text,
                ST_AsGeoJSON(o.area_of_ops) AS area_of_ops,
                o.planned_start,
                o.planned_end,
                o.actual_start,
                o.actual_end,
                o.objectives,
                o.created_at,
                o.updated_at,
                COUNT(oa.asset_id) FILTER (WHERE oa.removed_at IS NULL) AS asset_count
            FROM operations o
            LEFT JOIN operation_assets oa ON oa.operation_id = o.id
            WHERE {where}
            GROUP BY o.id
            ORDER BY o.actual_start DESC NULLS LAST, o.created_at DESC
            """,
            *params,
        )

    return [_row_to_operation(dict(r)) for r in rows]


@router.post("", response_model=OperationOut, status_code=status.HTTP_201_CREATED)
async def create_operation(
    body: OperationCreate,
    user: CurrentUser = Depends(get_current_user),
):
    """
    Create a new operation in PLANNING status. No AO geometry — set it separately
    via POST /operations/{id}/boundary.

    The separation is deliberate: the area_of_ops column UPDATE fires the
    operation_admin_coverage computation (migration 000030). Keeping creation
    and boundary as separate endpoints makes that trigger wiring unambiguous.
    """
    if not user.tenant_id:
        raise HTTPException(status_code=status.HTTP_403_FORBIDDEN)

    if body.type not in _VALID_TYPES:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail=f"type must be one of: {', '.join(sorted(_VALID_TYPES))}",
        )

    if body.classification not in _VALID_CLASSIFICATIONS:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail=f"classification must be one of: {', '.join(sorted(_VALID_CLASSIFICATIONS))}",
        )

    # Validate UUIDs from request
    commander_uuid = _parse_uuid(body.commander_id, "commander_id") if body.commander_id else None
    created_by_uuid = _parse_uuid(user.user_id, "user_id") if user.user_id else None

    async with tenant_transaction(user.tenant_id, user.user_id, user.clearance) as conn:
        row = await conn.fetchrow(
            """
            INSERT INTO operations (
                tenant_id, name, code, type, status, classification,
                commander_id, planned_start, planned_end, objectives,
                created_by, metadata
            ) VALUES (
                current_tenant_id(),
                $1, $2,
                $3::operation_type,
                'planning',
                $4::classification_level,
                $5::uuid,
                $6::timestamptz,
                $7::timestamptz,
                $8,
                $9::uuid,
                $10::jsonb
            )
            RETURNING
                id::text, name, code, type::text, status::text,
                classification::text, commander_id::text,
                ST_AsGeoJSON(area_of_ops) AS area_of_ops,
                planned_start, planned_end, actual_start, actual_end,
                objectives, created_at, updated_at
            """,
            body.name,
            body.code.upper(),        # codes are always uppercase
            body.type,
            body.classification,
            commander_uuid,
            body.planned_start,
            body.planned_end,
            body.objectives,
            created_by_uuid,
            json.dumps(body.metadata),
        )

    result = dict(row)
    result["asset_count"] = 0    # new operation has no assets yet
    return _row_to_operation(result)


@router.get("/{operation_id}", response_model=OperationOut)
async def get_operation(
    operation_id: str,
    user: CurrentUser = Depends(get_current_user),
):
    """
    Return full OPORD detail for a single operation.
    Clearance RLS hides classified operations from insufficiently cleared users.
    """
    if not user.tenant_id:
        raise HTTPException(status_code=status.HTTP_403_FORBIDDEN)

    async with tenant_transaction(user.tenant_id, user.user_id, user.clearance) as conn:
        row = await conn.fetchrow(
            """
            SELECT
                o.id::text, o.name, o.code, o.type::text, o.status::text,
                o.classification::text, o.commander_id::text,
                ST_AsGeoJSON(o.area_of_ops) AS area_of_ops,
                o.planned_start, o.planned_end, o.actual_start, o.actual_end,
                o.objectives, o.created_at, o.updated_at,
                COUNT(oa.asset_id) FILTER (WHERE oa.removed_at IS NULL) AS asset_count
            FROM operations o
            LEFT JOIN operation_assets oa ON oa.operation_id = o.id
            WHERE o.id         = $1::uuid
              AND o.tenant_id  = current_tenant_id()
            GROUP BY o.id
            """,
            operation_id,
        )

    if not row:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND)

    return _row_to_operation(dict(row))


@router.post("/{operation_id}/boundary", response_model=OperationOut)
async def set_boundary(
    operation_id: str,
    body: BoundarySet,
    request: Request,
    user: CurrentUser = Depends(get_current_user),
):
    """
    Set or replace the Area of Operations polygon for an operation.

    This is a separate endpoint from creation because setting area_of_ops is
    what triggers the operation_admin_coverage computation (migration 000030).
    The coverage table maps operations to admin districts for threat correlation.

    The AO can be updated at any lifecycle stage — commanders revise AOs.
    Broadcasts 'boundary_updated' to all connected clients.
    """
    if not user.tenant_id:
        raise HTTPException(status_code=status.HTTP_403_FORBIDDEN)

    if len(body.coordinates) < 4:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="AO polygon must have at least 4 coordinate pairs (3 vertices + closing point).",
        )

    coord_pairs = ", ".join(f"{lon} {lat}" for lon, lat in body.coordinates)
    wkt = f"POLYGON(({coord_pairs}))"

    async with tenant_transaction(user.tenant_id, user.user_id, user.clearance) as conn:
        row = await conn.fetchrow(
            """
            UPDATE operations SET
                area_of_ops = ST_SetSRID(ST_GeomFromText($2), 4326)
            WHERE id        = $1::uuid
              AND tenant_id = current_tenant_id()
            RETURNING
                id::text, name, code, type::text, status::text,
                classification::text, commander_id::text,
                ST_AsGeoJSON(area_of_ops) AS area_of_ops,
                planned_start, planned_end, actual_start, actual_end,
                objectives, created_at, updated_at
            """,
            operation_id,
            wkt,
        )

    if not row:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND)

    result = dict(row)

    # Count current assets for the response
    async with tenant_transaction(user.tenant_id, user.user_id, user.clearance) as conn:
        count = await conn.fetchval(
            """
            SELECT COUNT(*) FROM operation_assets
            WHERE operation_id = $1::uuid AND removed_at IS NULL
            """,
            operation_id,
        )
    result["asset_count"] = count or 0

    # Broadcast boundary_updated — frontend re-renders AO polygon
    await _broadcast_operation_update(
        request=request,
        tenant_id=user.tenant_id,
        operation_id=result["id"],
        name=result["name"],
        op_status=result["status"],
        op_type=result["type"],
        event="boundary_updated",
    )

    return _row_to_operation(result)


@router.patch("/{operation_id}/status", response_model=OperationOut)
async def transition_status(
    operation_id: str,
    body: StatusTransition,
    request: Request,
    user: CurrentUser = Depends(get_current_user),
):
    """
    Transition an operation's lifecycle status.

    Allowed transitions (validated before DB write):
        planning  → active, cancelled
        active    → suspended, complete, cancelled
        suspended → active, cancelled
        complete  → (terminal)
        cancelled → (terminal)

    Transitioning to 'active' sets actual_start if not already set.
    Transitioning to 'complete' or 'cancelled' sets actual_end.
    Broadcasts 'status_changed' to all connected clients via WebSocket.
    """
    if not user.tenant_id:
        raise HTTPException(status_code=status.HTTP_403_FORBIDDEN)

    # Fetch current status first — required for transition validation
    async with tenant_transaction(user.tenant_id, user.user_id, user.clearance) as conn:
        current = await conn.fetchrow(
            """
            SELECT id::text, name, type::text, status::text, actual_start, actual_end
            FROM operations
            WHERE id = $1::uuid AND tenant_id = current_tenant_id()
            """,
            operation_id,
        )

    if not current:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND)

    # Validate transition — raises 422 if invalid
    _validate_status_transition(current["status"], body.status)

    # Set timestamp fields on lifecycle transitions
    now = datetime.now(timezone.utc)
    actual_start = current["actual_start"]
    actual_end = current["actual_end"]

    if body.status == "active" and actual_start is None:
        actual_start = now
    elif body.status in {"completed", "cancelled"}:
        actual_end = now

    async with tenant_transaction(user.tenant_id, user.user_id, user.clearance) as conn:
        row = await conn.fetchrow(
            """
            UPDATE operations SET
                status       = $2::operation_status,
                actual_start = COALESCE(actual_start, $3::timestamptz),
                actual_end   = CASE
                    WHEN $2::operation_status IN ('completed', 'cancelled')
                    THEN COALESCE(actual_end, now())
                    ELSE actual_end
                END
            WHERE id        = $1::uuid
              AND tenant_id = current_tenant_id()
            RETURNING
                id::text, name, code, type::text, status::text,
                classification::text, commander_id::text,
                ST_AsGeoJSON(area_of_ops) AS area_of_ops,
                planned_start, planned_end, actual_start, actual_end,
                objectives, created_at, updated_at
            """,
            operation_id,
            body.status,
            actual_start,
        )

    result = dict(row)

    async with tenant_transaction(user.tenant_id, user.user_id, user.clearance) as conn:
        count = await conn.fetchval(
            "SELECT COUNT(*) FROM operation_assets WHERE operation_id = $1::uuid AND removed_at IS NULL",
            operation_id,
        )
    result["asset_count"] = count or 0

    # Auto-deactivate associated geofences when operation reaches a terminal status.
    # Business logic belongs here, not in a trigger — makes deactivation explicit,
    # testable, and visible in the route handler logs.
    if body.status in {"completed", "cancelled"}:
        async with tenant_transaction(user.tenant_id, user.user_id, user.clearance) as conn:
            deactivated = await conn.fetchval(
                """
                UPDATE geofences
                   SET is_active = false
                 WHERE operation_id = $1::uuid
                   AND tenant_id    = current_tenant_id()
                   AND is_active    = true
                RETURNING COUNT(*)
                """,
                operation_id,
            )
        if deactivated:
            import logging
            logging.getLogger(__name__).info(
                "[operations] Deactivated %d geofence(s) for operation %s → %s",
                deactivated, operation_id, body.status,
            )

    # Broadcast status_changed — frontend sidebar + map layer updates
    await _broadcast_operation_update(
        request=request,
        tenant_id=user.tenant_id,
        operation_id=result["id"],
        name=result["name"],
        op_status=result["status"],
        op_type=result["type"],
        event="status_changed",
    )

    return _row_to_operation(result)


@router.post("/{operation_id}/assets", response_model=OperationAssetOut, status_code=status.HTTP_201_CREATED)
async def assign_asset(
    operation_id: str,
    body: AssetAssign,
    request: Request,
    user: CurrentUser = Depends(get_current_user),
):
    """
    Assign an asset to an operation.

    Inserts into operation_assets. If the asset was previously removed
    (removed_at IS NOT NULL), clears removed_at instead of inserting a duplicate.

    Broadcasts 'asset_assigned' to all connected clients.
    """
    if not user.tenant_id:
        raise HTTPException(status_code=status.HTTP_403_FORBIDDEN)

    asset_uuid = _parse_uuid(body.asset_id, "asset_id")
    assigned_by_uuid = _parse_uuid(user.user_id, "user_id") if user.user_id else None

    async with tenant_transaction(user.tenant_id, user.user_id, user.clearance) as conn:
        # Upsert: re-assign if previously removed, insert if new
        row = await conn.fetchrow(
            """
            INSERT INTO operation_assets (operation_id, asset_id, assigned_by)
            VALUES ($1::uuid, $2::uuid, $3::uuid)
            ON CONFLICT (operation_id, asset_id) DO UPDATE
                SET removed_at   = NULL,
                    assigned_at  = now(),
                    assigned_by  = EXCLUDED.assigned_by
            RETURNING
                operation_id::text,
                asset_id::text,
                assigned_at,
                removed_at
            """,
            operation_id,
            asset_uuid,
            assigned_by_uuid,
        )

        # Fetch asset details for the response and broadcast
        asset = await conn.fetchrow(
            """
            SELECT name, callsign, asset_type::text
            FROM assets
            WHERE id = $1::uuid AND tenant_id = current_tenant_id()
            """,
            asset_uuid,
        )

    if not asset:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Asset not found or does not belong to this tenant.",
        )

    # Fetch operation name/type for the broadcast
    async with tenant_transaction(user.tenant_id, user.user_id, user.clearance) as conn:
        op = await conn.fetchrow(
            "SELECT name, status::text, type::text FROM operations WHERE id = $1::uuid",
            operation_id,
        )

    await _broadcast_operation_update(
        request=request,
        tenant_id=user.tenant_id,
        operation_id=operation_id,
        name=op["name"],
        op_status=op["status"],
        op_type=op["type"],
        event="asset_assigned",
    )

    return OperationAssetOut(
        operation_id=row["operation_id"],
        asset_id=row["asset_id"],
        asset_name=asset["name"],
        callsign=asset["callsign"],
        asset_type=asset["asset_type"],
        assigned_at=row["assigned_at"].isoformat(),
        removed_at=row["removed_at"].isoformat() if row["removed_at"] else None,
    )


@router.delete("/{operation_id}/assets/{asset_id}", status_code=status.HTTP_204_NO_CONTENT)
async def remove_asset(
    operation_id: str,
    asset_id: str,
    user: CurrentUser = Depends(get_current_user),
):
    """
    Remove an asset from an operation by setting removed_at = now().

    Does not hard-delete the operation_assets row — AAR needs full
    assignment history to reconstruct who was where during an operation.
    """
    if not user.tenant_id:
        raise HTTPException(status_code=status.HTTP_403_FORBIDDEN)

    asset_uuid = _parse_uuid(asset_id, "asset_id")

    async with tenant_transaction(user.tenant_id, user.user_id, user.clearance) as conn:
        result = await conn.execute(
            """
            UPDATE operation_assets
               SET removed_at = now()
             WHERE operation_id = $1::uuid
               AND asset_id     = $2::uuid
               AND removed_at   IS NULL
               AND EXISTS (
                   SELECT 1 FROM operations o
                   WHERE o.id = operation_id
                     AND o.tenant_id = current_tenant_id()
               )
            """,
            operation_id,
            asset_uuid,
        )

    if result == "UPDATE 0":
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Assignment not found or asset already removed.",
        )


@router.get("/{operation_id}/assets", response_model=list[OperationAssetOut])
async def list_assets(
    operation_id: str,
    user: CurrentUser = Depends(get_current_user),
):
    """
    List all assets currently assigned to this operation (removed_at IS NULL).
    """
    if not user.tenant_id:
        raise HTTPException(status_code=status.HTTP_403_FORBIDDEN)

    async with tenant_transaction(user.tenant_id, user.user_id, user.clearance) as conn:
        rows = await conn.fetch(
            """
            SELECT
                oa.operation_id::text,
                oa.asset_id::text,
                a.name          AS asset_name,
                a.callsign,
                a.asset_type::text,
                oa.assigned_at,
                oa.removed_at
            FROM operation_assets oa
            JOIN assets a ON a.id = oa.asset_id
            JOIN operations o ON o.id = oa.operation_id
            WHERE oa.operation_id = $1::uuid
              AND oa.removed_at   IS NULL
              AND o.tenant_id     = current_tenant_id()
            ORDER BY oa.assigned_at
            """,
            operation_id,
        )

    return [
        OperationAssetOut(
            operation_id=r["operation_id"],
            asset_id=r["asset_id"],
            asset_name=r["asset_name"],
            callsign=r["callsign"],
            asset_type=r["asset_type"],
            assigned_at=r["assigned_at"].isoformat(),
            removed_at=r["removed_at"].isoformat() if r["removed_at"] else None,
        )
        for r in rows
    ]
