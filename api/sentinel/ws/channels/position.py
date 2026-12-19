"""
SENTINEL — PositionListenerChannel

Subscribes to: position_channel
Backing table: asset_positions
Drain pattern: high-water mark (_last_position_check timestamp)

Positions are continuous telemetry, not acknowledged events. The drain
pattern tracks a high-water mark (the last received_at timestamp processed).
On reconnect, the mark resets to now() - 30s to catch up on missed updates
without replaying the entire position history.

Superseded positions (superseded_by IS NOT NULL) are excluded from the live
feed — only the winning position from each source pair is broadcast.

NOTIFY payload: empty (wake-up only). All data comes from asset_positions.
"""

import logging
from datetime import datetime, timedelta, timezone
from typing import TYPE_CHECKING

from sentinel.ws.channels.base import ListenerChannel

if TYPE_CHECKING:
    from sentinel.ws.manager import WebSocketManager

logger = logging.getLogger(__name__)

# Lookback window on reconnect — catch positions missed during downtime
_RECONNECT_LOOKBACK_SECONDS = 30


class PositionListenerChannel(ListenerChannel):
    """
    Broadcasts live asset position updates to tenant-scoped WS connections.

    Source: asset_positions WHERE received_at > _last_position_check
            AND superseded_by IS NULL
    Output: { type: 'live_position', asset_id, name, callsign, ... }
    """

    channel_name = "position_channel"

    def __init__(self, ws_manager: "WebSocketManager") -> None:
        super().__init__(ws_manager)
        # High-water mark — reset on each connect so we look back 30s
        self._last_position_check: datetime | None = None

    async def _drain(self) -> None:
        """
        Read asset positions received since _last_position_check and broadcast
        live_position events to connected WebSocket clients (per tenant).

        Excludes superseded positions so multi-source deduplication is
        reflected in the live feed without additional filtering client-side.
        """
        if self._conn is None or self._conn.is_closed():
            return

        now_ts: datetime = await self._conn.fetchval("SELECT now()")
        since: datetime = (
            self._last_position_check
            or (now_ts - timedelta(seconds=_RECONNECT_LOOKBACK_SECONDS))
        )

        rows = await self._conn.fetch(
            """
            SELECT ap.asset_id, ap.tenant_id,
                   ST_X(ap.position)  AS lon,
                   ST_Y(ap.position)  AS lat,
                   ap.altitude_m, ap.speed_knots, ap.course_deg,
                   ap.source::text    AS source,
                   ap.recorded_at,
                   a.name, a.callsign, a.asset_type
            FROM asset_positions ap
            JOIN assets a ON a.id = ap.asset_id
            WHERE ap.received_at    > $1
              AND ap.superseded_by IS NULL
            ORDER BY ap.recorded_at ASC
            """,
            since,
        )

        # Advance high-water mark regardless — avoids re-reading on next drain
        self._last_position_check = now_ts

        if not rows:
            return

        logger.debug("[position_channel] Broadcasting %d position update(s).", len(rows))
        for row in rows:
            await self._ws_manager.broadcast_to_tenant(
                tenant_id=str(row["tenant_id"]),
                message={
                    "type":        "live_position",
                    "v":           1,
                    "asset_id":    str(row["asset_id"]),
                    "name":        row["name"],
                    "callsign":    row["callsign"],
                    "asset_type":  row["asset_type"],
                    "source":      row["source"],
                    "lon":         row["lon"],
                    "lat":         row["lat"],
                    "altitude_m":  row["altitude_m"],
                    "speed_knots": row["speed_knots"],
                    "course_deg":  row["course_deg"],
                    "recorded_at": row["recorded_at"].isoformat(),
                },
            )
