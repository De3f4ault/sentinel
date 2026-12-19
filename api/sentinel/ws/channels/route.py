"""
SENTINEL — RouteListenerChannel

Subscribes to: route_channel
Backing table: active_routes
Drain pattern: threat intersection — find active routes whose stored
               geometry intersects the newly activated threat buffer.

The NOTIFY payload carries threat position and radius as JSON:
  { "threat_id": "...", "event_type": "...", "radius_m": 5000,
    "lng": 45.123, "lat": 11.456, "expires_at": "..." }

Targeted path (payload parseable):
  UPDATE active_routes SET status='invalidated'
  WHERE status='active'
  AND ST_DWithin(route_geometry, ST_MakePoint(lng, lat)::geography, radius_m)

Fallback path (payload empty or unparseable):
  UPDATE active_routes SET status='invalidated'
  FROM threat_events
  WHERE active_routes.status='active'
  AND ST_DWithin(route_geometry, threat_events.location::geography,
                 threat_events.buffer_radius_m)
  AND (threat_events.expires_at IS NULL OR threat_events.expires_at > now())

Both paths use RETURNING id, tenant_id to drive WS broadcasts.

Note on ST_DWithin and SRID:
  route_geometry is GEOMETRY(LINESTRING, 4326).
  ST_DWithin on geometry uses degrees — not metres. For metre-accurate
  DWithin, cast both sides to geography:
    ST_DWithin(route_geometry::geography, point::geography, radius_m)
  This is done in both query paths below.

NOTIFY payload: JSON with threat coordinates (best-effort, falls back
                to full table scan on parse failure).
"""

import asyncio
import json
import logging
import time
from datetime import datetime, timezone
from typing import TYPE_CHECKING

from sentinel.ws.channels.base import ListenerChannel

if TYPE_CHECKING:
    from sentinel.ws.manager import WebSocketManager

logger = logging.getLogger(__name__)


class RouteListenerChannel(ListenerChannel):
    """
    Invalidates active routes whose geometry intersects a new threat buffer
    and broadcasts route_update (event=invalidated) to affected tenants.

    Source: active_routes WHERE status='active'
            intersecting new threat geometry
    Output: { type: 'route_update', payload: { route_id, event, status } }
    """

    channel_name = "route_channel"

    async def _handle(self, payload: str) -> None:
        """
        Override: use the NOTIFY payload for a targeted query when possible.
        Falls back to full drain if payload cannot be parsed.
        """
        if self._conn is None or self._conn.is_closed():
            return
        await self._drain(payload)

    async def _drain(self, payload: str = "") -> None:  # type: ignore[override]
        """
        Invalidate active routes intersecting the threat described in payload.

        The payload override makes the method signature different from the ABC
        (which takes no args). The ABC calls _drain() with no args via _handle()
        default — RouteListenerChannel overrides _handle() so the ABC default
        is never invoked. This is intentional: the payload carries the threat
        position needed for the targeted query path.
        """
        if self._conn is None or self._conn.is_closed():
            return

        # Parse payload
        try:
            data = json.loads(payload) if payload else {}
        except json.JSONDecodeError:
            data = {}

        lng      = data.get("lng")
        lat      = data.get("lat")
        radius_m = data.get("radius_m", 5000)
        use_targeted = lng is not None and lat is not None

        if use_targeted:
            # Targeted: cast to geography for metre-accurate DWithin
            rows = await self._conn.fetch(
                """
                UPDATE active_routes
                   SET status         = 'invalidated'::route_status,
                       invalidated_at = now()
                 WHERE status = 'active'::route_status
                   AND ST_DWithin(
                         route_geometry::geography,
                         ST_SetSRID(ST_MakePoint($1, $2), 4326)::geography,
                         $3
                       )
                RETURNING id::text, tenant_id::text
                """,
                lng, lat, float(radius_m),
            )
        else:
            # Fallback: full scan against all active, non-expired threats
            rows = await self._conn.fetch(
                """
                UPDATE active_routes ar
                   SET status         = 'invalidated'::route_status,
                       invalidated_at = now()
                  FROM threat_events te
                 WHERE ar.status = 'active'::route_status
                   AND (te.expires_at IS NULL OR te.expires_at > now())
                   AND ST_DWithin(
                         ar.route_geometry::geography,
                         te.location::geography,
                         te.buffer_radius_m::float
                       )
                RETURNING ar.id::text AS id, ar.tenant_id::text AS tenant_id
                """,
            )

        if not rows:
            return

        logger.info(
            "[route_channel] %d route(s) invalidated. Targeted=%s, pos=(%.4f, %.4f).",
            len(rows),
            use_targeted,
            lng or 0.0,
            lat or 0.0,
        )

        ts = datetime.now(timezone.utc).isoformat()
        seq_base = int(time.time() * 1000) % (2 ** 31)

        for i, row in enumerate(rows):
            await self._ws_manager.broadcast_to_tenant(
                tenant_id=row["tenant_id"],
                message={
                    "type":      "route_update",
                    "v":         1,
                    "seq":       seq_base + i,
                    "tenant_id": row["tenant_id"],
                    "ts":        ts,
                    "payload": {
                        "route_id": row["id"],
                        "event":    "invalidated",
                        "status":   "invalidated",
                    },
                },
            )
