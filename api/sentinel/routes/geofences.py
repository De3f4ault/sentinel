"""
SENTINEL — Geofence routes (Phase 2B)

GET    /geofences              → list all active geofences for the tenant
POST   /geofences              → create a new geofence (from draw tool GeoJSON)
GET    /geofences/{id}         → single geofence detail
DELETE /geofences/{id}         → deactivate a geofence (soft delete)
"""

import json

from fastapi import APIRouter, Depends, HTTPException, status
from pydantic import BaseModel, Field

from sentinel.auth.jwt import CurrentUser, get_current_user
from sentinel.db.connection import tenant_transaction

router = APIRouter(prefix="/geofences", tags=["Geofences"])


# ---------------------------------------------------------------------------
# Request / response models
# ---------------------------------------------------------------------------

class GeofenceCreate(BaseModel):
    name:               str
    zone_type:          str = Field(..., description="exclusion | permissive | observation | staging")
    # GeoJSON Polygon coordinates [[lon, lat], ...] — exterior ring, closed
    coordinates:        list[list[float]]
    altitude_floor_m:   float | None = None
    altitude_ceiling_m: float | None = None
    priority:           int = 0
    applies_to:         list[str] = []          # asset_type enum values, empty = all
    classification:     str = "UNCLASSIFIED"
    valid_from:         str | None = None       # ISO-8601
    valid_until:        str | None = None       # ISO-8601
    operation_id:       str | None = None       # optional: associate with an operation


class GeofenceOut(BaseModel):
    id:                 str
    name:               str
    zone_type:          str
    # GeoJSON geometry for map rendering
    geometry:           dict
    altitude_floor_m:   float | None
    altitude_ceiling_m: float | None
    priority:           int
    applies_to:         list[str]
    classification:     str
    is_active:          bool
    valid_from:         str | None
    valid_until:        str | None
    operation_id:       str | None    # None if not linked to an operation
    created_at:         str


# ---------------------------------------------------------------------------
# Zone type → map styling hint (passed through to frontend)
# ---------------------------------------------------------------------------
_ZONE_TYPES = {"exclusion", "permissive", "observation", "staging"}


# ---------------------------------------------------------------------------
# Routes
# ---------------------------------------------------------------------------

@router.get("", response_model=list[GeofenceOut])
async def list_geofences(user: CurrentUser = Depends(get_current_user)):
    """
    List all active geofences for the authenticated tenant.

    Returns GeoJSON geometry for direct consumption by MapLibre addSource().
    """
    if not user.tenant_id:
        raise HTTPException(status_code=status.HTTP_403_FORBIDDEN)

    async with tenant_transaction(user.tenant_id, user.user_id, user.clearance) as conn:
        rows = await conn.fetch(
            """
            SELECT
                id::text,
                name,
                zone_type::text,
                ST_AsGeoJSON(boundary) AS geometry,
                altitude_floor_m,
                altitude_ceiling_m,
                priority,
                applies_to::text[]             AS applies_to,
                classification::text,
                is_active,
                valid_from,
                valid_until,
                operation_id::text,
                created_at
            FROM geofences
            WHERE tenant_id = current_tenant_id()
              AND is_active  = true
            ORDER BY priority DESC, name
            """
        )

    return [
        GeofenceOut(
            id=r["id"],
            name=r["name"],
            zone_type=r["zone_type"],
            geometry=json.loads(r["geometry"]),
            altitude_floor_m=r["altitude_floor_m"],
            altitude_ceiling_m=r["altitude_ceiling_m"],
            priority=r["priority"],
            applies_to=list(r["applies_to"] or []),
            classification=r["classification"],
            is_active=r["is_active"],
            valid_from=r["valid_from"].isoformat() if r["valid_from"] else None,
            valid_until=r["valid_until"].isoformat() if r["valid_until"] else None,
            operation_id=r["operation_id"],
            created_at=r["created_at"].isoformat(),
        )
        for r in rows
    ]


@router.post("", response_model=GeofenceOut, status_code=status.HTTP_201_CREATED)
async def create_geofence(
    body: GeofenceCreate,
    user: CurrentUser = Depends(get_current_user),
):
    """
    Create a new geofence from a GeoJSON polygon drawn in the browser.

    The `coordinates` field is the exterior ring of a GeoJSON Polygon:
        [[lon1, lat1], [lon2, lat2], ..., [lon1, lat1]]
    The ring must be closed (first == last coordinate).

    zone_type must be one of: exclusion | permissive | observation | staging
    """
    if not user.tenant_id:
        raise HTTPException(status_code=status.HTTP_403_FORBIDDEN)

    if body.zone_type not in _ZONE_TYPES:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail=f"zone_type must be one of: {', '.join(sorted(_ZONE_TYPES))}",
        )

    if len(body.coordinates) < 4:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="Polygon must have at least 4 coordinate pairs (3 vertices + closing point).",
        )

    # Build WKT polygon from coordinates for PostGIS ingestion.
    # ST_GeomFromText validates geometry; PostGIS will raise on invalid rings.
    coord_pairs = ", ".join(f"{lon} {lat}" for lon, lat in body.coordinates)
    wkt = f"POLYGON(({coord_pairs}))"

    # Validate optional operation_id
    import uuid as _uuid
    try:
        created_by_uuid = str(_uuid.UUID(user.user_id)) if user.user_id else None
    except (ValueError, AttributeError):
        created_by_uuid = None

    try:
        op_uuid = str(_uuid.UUID(body.operation_id)) if body.operation_id else None
    except (ValueError, AttributeError):
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail=f"Invalid UUID for field 'operation_id': {body.operation_id!r}",
        )

    async with tenant_transaction(user.tenant_id, user.user_id, user.clearance) as conn:
        row = await conn.fetchrow(
            """
            INSERT INTO geofences (
                tenant_id, name, zone_type, boundary,
                altitude_floor_m, altitude_ceiling_m,
                priority, applies_to, classification,
                created_by, valid_from, valid_until, operation_id
            ) VALUES (
                current_tenant_id(),
                $1,
                $2::geofence_type,
                ST_SetSRID(ST_GeomFromText($3), 4326),
                $4, $5, $6,
                $7::text[]::asset_type[],
                $8::classification_level,
                $9::uuid,
                $10::timestamptz,
                $11::timestamptz,
                $12::uuid
            )
            RETURNING
                id::text, name, zone_type::text,
                ST_AsGeoJSON(boundary) AS geometry,
                altitude_floor_m, altitude_ceiling_m,
                priority, applies_to::text[], classification::text,
                is_active, valid_from, valid_until, operation_id::text, created_at
            """,
            body.name,
            body.zone_type,
            wkt,
            body.altitude_floor_m,
            body.altitude_ceiling_m,
            body.priority,
            list(body.applies_to),
            body.classification,
            created_by_uuid,
            body.valid_from,
            body.valid_until,
            op_uuid,
        )

    return GeofenceOut(
        id=row["id"],
        name=row["name"],
        zone_type=row["zone_type"],
        geometry=json.loads(row["geometry"]),
        altitude_floor_m=row["altitude_floor_m"],
        altitude_ceiling_m=row["altitude_ceiling_m"],
        priority=row["priority"],
        applies_to=list(row["applies_to"] or []),
        classification=row["classification"],
        is_active=row["is_active"],
        valid_from=row["valid_from"].isoformat() if row["valid_from"] else None,
        valid_until=row["valid_until"].isoformat() if row["valid_until"] else None,
        created_at=row["created_at"].isoformat(),
    )


@router.get("/{geofence_id}", response_model=GeofenceOut)
async def get_geofence(
    geofence_id: str,
    user: CurrentUser = Depends(get_current_user),
):
    """Return a single geofence. RLS enforces tenant isolation."""
    if not user.tenant_id:
        raise HTTPException(status_code=status.HTTP_403_FORBIDDEN)

    async with tenant_transaction(user.tenant_id, user.user_id, user.clearance) as conn:
        row = await conn.fetchrow(
            """
            SELECT
                id::text, name, zone_type::text,
                ST_AsGeoJSON(boundary) AS geometry,
                altitude_floor_m, altitude_ceiling_m,
                priority, applies_to::text[], classification::text,
                is_active, valid_from, valid_until, created_at
            FROM geofences
            WHERE id = $1::uuid
              AND tenant_id = current_tenant_id()
            """,
            geofence_id,
        )

    if not row:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND)

    return GeofenceOut(
        id=row["id"],
        name=row["name"],
        zone_type=row["zone_type"],
        geometry=json.loads(row["geometry"]),
        altitude_floor_m=row["altitude_floor_m"],
        altitude_ceiling_m=row["altitude_ceiling_m"],
        priority=row["priority"],
        applies_to=list(row["applies_to"] or []),
        classification=row["classification"],
        is_active=row["is_active"],
        valid_from=row["valid_from"].isoformat() if row["valid_from"] else None,
        valid_until=row["valid_until"].isoformat() if row["valid_until"] else None,
        operation_id=row["operation_id"],
        created_at=row["created_at"].isoformat(),
    )


@router.delete("/{geofence_id}", status_code=status.HTTP_204_NO_CONTENT)
async def deactivate_geofence(
    geofence_id: str,
    user: CurrentUser = Depends(get_current_user),
):
    """
    Soft-delete a geofence by setting is_active = false.

    Does not delete the row — breach history referencing this geofence is
    preserved for AAR. The geofence simply stops being checked by the trigger.
    """
    if not user.tenant_id:
        raise HTTPException(status_code=status.HTTP_403_FORBIDDEN)

    async with tenant_transaction(user.tenant_id, user.user_id, user.clearance) as conn:
        result = await conn.execute(
            """
            UPDATE geofences
               SET is_active = false
             WHERE id        = $1::uuid
               AND tenant_id = current_tenant_id()
               AND is_active = true
            """,
            geofence_id,
        )

    # asyncpg returns 'UPDATE N' string
    if result == "UPDATE 0":
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Geofence not found or already inactive.",
        )
