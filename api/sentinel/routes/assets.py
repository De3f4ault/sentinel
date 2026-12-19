"""
SENTINEL — Asset routes (Phase 2A)

GET  /assets                 → list all assets for the authenticated tenant
GET  /assets/{id}            → single asset with last_position
GET  /assets/{id}/positions  → recent position track (last N minutes)
"""

from fastapi import APIRouter, Depends, HTTPException, Query, status
from pydantic import BaseModel

from sentinel.auth.jwt import CurrentUser, get_current_user
from sentinel.db.connection import tenant_transaction

router = APIRouter(prefix="/assets", tags=["Assets"])


# ---------------------------------------------------------------------------
# Response models
# ---------------------------------------------------------------------------

class Position(BaseModel):
    lon: float
    lat: float
    altitude_m: float | None
    speed_knots: float | None
    course_deg: float | None
    recorded_at: str


class AssetOut(BaseModel):
    id: str
    name: str
    callsign: str | None
    asset_type: str
    is_active: bool
    last_position: Position | None
    last_seen_at: str | None


class PositionTrack(BaseModel):
    asset_id: str
    positions: list[Position]


# ---------------------------------------------------------------------------
# Routes
# ---------------------------------------------------------------------------

@router.get("", response_model=list[AssetOut])
async def list_assets(user: CurrentUser = Depends(get_current_user)):
    """
    List all assets for the authenticated tenant.

    Returns assets with their denormalized last_position from the assets table.
    For real-time updates use the WebSocket — this endpoint is for initial page load.
    """
    if not user.tenant_id:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="JOC users do not have a tenant context.",
        )

    async with tenant_transaction(user.tenant_id, user.user_id, user.clearance) as conn:
        rows = await conn.fetch(
            """
            SELECT
                id::text,
                name,
                callsign,
                asset_type::text,
                is_active,
                ST_X(last_position)  AS lon,
                ST_Y(last_position)  AS lat,
                last_speed_knots,
                last_heading_deg,
                last_seen_at
            FROM assets
            WHERE tenant_id = current_tenant_id()
            ORDER BY name
            """
        )

    result = []
    for r in rows:
        last_pos = None
        if r["lon"] is not None:
            last_pos = Position(
                lon=r["lon"],
                lat=r["lat"],
                altitude_m=None,
                speed_knots=r["last_speed_knots"],
                course_deg=r["last_heading_deg"],
                recorded_at=r["last_seen_at"].isoformat() if r["last_seen_at"] else "",
            )
        result.append(AssetOut(
            id=r["id"],
            name=r["name"],
            callsign=r["callsign"],
            asset_type=r["asset_type"],
            is_active=r["is_active"],
            last_position=last_pos,
            last_seen_at=r["last_seen_at"].isoformat() if r["last_seen_at"] else None,
        ))

    return result


@router.get("/{asset_id}/positions", response_model=PositionTrack)
async def get_position_track(
    asset_id: str,
    minutes: int = Query(default=30, ge=1, le=1440),
    user: CurrentUser = Depends(get_current_user),
):
    """
    Return the position track for an asset over the last N minutes.

    Used for AAR replay and trail rendering on the map.
    Default: last 30 minutes. Max: 24 hours (1440 minutes).
    """
    if not user.tenant_id:
        raise HTTPException(status_code=status.HTTP_403_FORBIDDEN)

    async with tenant_transaction(user.tenant_id, user.user_id, user.clearance) as conn:
        rows = await conn.fetch(
            """
            SELECT
                ST_X(position) AS lon,
                ST_Y(position) AS lat,
                altitude_m,
                speed_knots,
                course_deg,
                recorded_at
            FROM asset_positions
            WHERE asset_id = $1::uuid
              AND tenant_id = current_tenant_id()
              AND recorded_at >= now() - ($2 || ' minutes')::interval
            ORDER BY recorded_at ASC
            """,
            asset_id,
            str(minutes),
        )

    return PositionTrack(
        asset_id=asset_id,
        positions=[
            Position(
                lon=r["lon"],
                lat=r["lat"],
                altitude_m=r["altitude_m"],
                speed_knots=r["speed_knots"],
                course_deg=r["course_deg"],
                recorded_at=r["recorded_at"].isoformat(),
            )
            for r in rows
        ],
    )
