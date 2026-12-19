"""
PostgreSQL NOTIFY listener — breach, position, and route invalidation pipeline.

ARCHITECTURE: NOTIFY AS WAKE-UP SIGNAL ONLY
--------------------------------------------
PostgreSQL NOTIFY is fire-and-forget. If no listener is connected when a
NOTIFY fires, the notification is silently discarded by PostgreSQL.

SENTINEL uses NOTIFY exclusively as a wake-up signal. The NOTIFY payload
is always empty. All data comes from the database tables.

On any NOTIFY received on 'breach_channel':
    1. Read ALL rows from breach_events WHERE acknowledged = false
    2. Push each to connected commanders via WebSocket (by tenant_id)
    3. Mark each row acknowledged

On any NOTIFY received on 'position_channel':
    1. Read rows from asset_positions WHERE received_at > _last_position_check
    2. Push each as live_position event to connected clients (by tenant_id)
    3. Advance _last_position_check to now()

On reconnect after ANY disconnection:
    1. Immediately drain unacknowledged breach_events and recent positions
    2. Then resume listening for NOTIFY wake-ups
"""

import asyncio
import logging
from typing import TYPE_CHECKING

import asyncpg

from sentinel.config import settings

if TYPE_CHECKING:
    from sentinel.ws.manager import WebSocketManager

logger = logging.getLogger(__name__)

# Reconnect backoff: start at 1s, double on each failure, cap at 30s
_RECONNECT_INITIAL_DELAY = 1.0
_RECONNECT_MAX_DELAY = 30.0


class NotifyListener:
    """
    Persistent PostgreSQL NOTIFY listener.

    Maintains a dedicated connection (not from the PgBouncer pool — LISTEN
    requires a persistent session-level connection). Reconnects automatically
    with exponential backoff.

    Uses sentinel_worker role (BYPASSRLS) for cross-tenant breach reads.
    One instance per SENTINEL API process.
    """

    def __init__(self, ws_manager: "WebSocketManager") -> None:
        self._ws_manager = ws_manager
        self._conn: asyncpg.Connection | None = None
        self._running = False
        # Serialises query operations on self._conn.
        # asyncpg connections are not re-entrant: both _handle_breach_notify()
        # and _handle_position_notify() are scheduled concurrently via
        # asyncio.ensure_future() and both need to query self._conn.
        # Without this lock, the second caller raises:
        #   InterfaceError: cannot perform operation: another operation is in progress
        self._query_lock = asyncio.Lock()
        # High-water mark for position drain: positions received after this timestamp
        # are considered new. Reset on each connect so we always catch up on reconnect.
        self._last_position_check: "datetime | None" = None

    async def start(self) -> None:
        """Start the listener loop. Run as a background asyncio task."""
        self._running = True
        delay = _RECONNECT_INITIAL_DELAY

        while self._running:
            try:
                await self._connect_and_listen()
                # If we return normally, we were asked to stop.
                delay = _RECONNECT_INITIAL_DELAY
            except (asyncpg.PostgresError, OSError, asyncio.TimeoutError) as exc:
                logger.warning(
                    "NOTIFY listener disconnected: %s. Reconnecting in %.1fs.",
                    exc,
                    delay,
                )
                await asyncio.sleep(delay)
                delay = min(delay * 2, _RECONNECT_MAX_DELAY)

    async def stop(self) -> None:
        """Signal the listener to stop. Called during application shutdown."""
        self._running = False
        if self._conn and not self._conn.is_closed():
            await self._conn.close()

    async def _connect_and_listen(self) -> None:
        """
        Open a dedicated connection, drain any missed events, then listen.

        Connects as sentinel_worker (BYPASSRLS) directly to PostgreSQL,
        not through PgBouncer — LISTEN requires a persistent session.
        """
        self._conn = await asyncpg.connect(dsn=settings.database_url_listener)
        logger.info("NOTIFY listener connected (sentinel_worker, BYPASSRLS).")

        try:
            # Step 1: Before registering LISTEN, drain all unacknowledged
            # events that occurred while we were disconnected.
            await self._drain_unacknowledged()
            await self._drain_positions()  # catch up on positions missed during downtime

            # Step 2: Register listeners
            await self._conn.add_listener("breach_channel",  self._on_breach_notify)
            await self._conn.add_listener("position_channel", self._on_position_notify)
            await self._conn.add_listener("route_channel",    self._on_route_notify)

            logger.info("NOTIFY listener registered on breach_channel, position_channel, route_channel.")

            # Step 3: Keep alive until disconnected or stopped
            while self._running and not self._conn.is_closed():
                await asyncio.sleep(5)

        finally:
            if not self._conn.is_closed():
                await self._conn.close()

    async def _drain_unacknowledged(self) -> None:
        """
        Read and deliver all unacknowledged breach events.

        Called on connect/reconnect before LISTEN is registered.
        This is what ensures breach events are never lost across restarts.

        No RLS filtering — sentinel_worker has BYPASSRLS, so this reads
        across all tenants. Each event is routed by tenant_id in _deliver_breach.
        """
        rows = await self._conn.fetch(
            """
            SELECT id, seq, tenant_id, asset_id, geofence_id,
                   breach_type, detected_at, asset_position
            FROM breach_events
            WHERE acknowledged = false
            ORDER BY seq ASC
            """
        )

        if rows:
            logger.info(
                "Draining %d unacknowledged breach event(s) from reconnect.",
                len(rows),
            )
            for row in rows:
                await self._deliver_breach(dict(row))

    def _on_breach_notify(
        self,
        conn: asyncpg.Connection,
        pid: int,
        channel: str,
        payload: str,
    ) -> None:
        """
        Called by asyncpg when a NOTIFY fires on breach_channel.

        The payload is always empty — we ignore it.
        We schedule a database read on the event loop.
        """
        asyncio.ensure_future(self._handle_breach_notify())

    async def _handle_breach_notify(self) -> None:
        """Read unacknowledged breach events and push to WebSocket managers."""
        if self._conn is None or self._conn.is_closed():
            return
        async with self._query_lock:
            await self._drain_unacknowledged()

    def _on_route_notify(
        self,
        conn: asyncpg.Connection,
        pid: int,
        channel: str,
        payload: str,
    ) -> None:
        """Wake-up: a threat_events row was inserted/updated. Check route intersection."""
        asyncio.ensure_future(self._handle_route_invalidation(payload))

    async def _handle_route_invalidation(self, payload: str = "") -> None:
        """
        Invalidate active routes whose stored geometry intersects the threat buffer.

        The NOTIFY payload contains:
            threat_id, event_type, radius_m, lng, lat, expires_at

        Steps:
          1. Parse payload to get threat position + radius.
          2. Find active routes whose route_geometry intersects the threat buffer.
          3. Update their status → 'invalidated'.
          4. Broadcast route_update (event=invalidated) to affected tenants.

        Uses sentinel_worker connection (BYPASSRLS) — reads across all tenants.
        """
        import json
        from datetime import datetime, timezone

        if self._conn is None or self._conn.is_closed():
            return

        try:
            data = json.loads(payload) if payload else {}
        except json.JSONDecodeError:
            data = {}

        lng      = data.get("lng")
        lat      = data.get("lat")
        radius_m = data.get("radius_m", 5000)

        # If we can't extract threat position from payload, fall back to
        # a full scan of all active routes against all active threats.
        # This is slower but guarantees correctness on payload parse failure.
        use_targeted = lng is not None and lat is not None

        async with self._query_lock:
            if use_targeted:
                # Targeted: only routes intersecting this specific threat buffer
                rows = await self._conn.fetch("""
                    UPDATE active_routes
                       SET status = 'invalidated',
                           invalidated_at = now()
                     WHERE status = 'active'
                       AND ST_DWithin(
                             route_geometry,
                             ST_SetSRID(ST_MakePoint($1, $2), 4326),
                             $3 / 111320.0
                           )
                    RETURNING id::text, tenant_id::text
                """, lng, lat, radius_m)
            else:
                # Fallback: any active route intersecting any active threat
                rows = await self._conn.fetch("""
                    UPDATE active_routes ar
                       SET status = 'invalidated',
                           invalidated_at = now()
                      FROM threat_events te
                     WHERE ar.status = 'active'
                       AND (te.expires_at IS NULL OR te.expires_at > now())
                       AND ST_DWithin(
                             ar.route_geometry,
                             te.location,
                             te.buffer_radius_m / 111320.0
                           )
                    RETURNING ar.id::text AS id, ar.tenant_id::text AS tenant_id
                """)

            if not rows:
                return

            logger.info(
                "Route invalidation: %d route(s) invalidated by threat at (%.4f, %.4f).",
                len(rows), lng or 0.0, lat or 0.0,
            )

            import time
            ts = datetime.now(timezone.utc).isoformat()
            for row in rows:
                await self._ws_manager.broadcast_to_tenant(
                    tenant_id=row["tenant_id"],
                    message={
                        "type":      "route_update",
                        "v":         1,
                        "seq":       int(time.time() * 1000) % (2**31),
                        "tenant_id": row["tenant_id"],
                        "ts":        ts,
                        "payload": {
                            "route_id": row["id"],
                            "event":    "invalidated",
                            "status":   "invalidated",
                        },
                    },
                )

    # -------------------------------------------------------------------------
    # Position channel — live asset GPS positions
    # -------------------------------------------------------------------------

    def _on_position_notify(
        self,
        conn: asyncpg.Connection,
        pid: int,
        channel: str,
        payload: str,
    ) -> None:
        """Wake-up signal: one or more new asset positions were written."""
        asyncio.ensure_future(self._handle_position_notify())

    async def _handle_position_notify(self) -> None:
        """Read new positions since last check and broadcast to connected clients."""
        if self._conn is None or self._conn.is_closed():
            return
        async with self._query_lock:
            await self._drain_positions()

    async def _drain_positions(self) -> None:
        """
        Read asset positions inserted since _last_position_check and push
        live_position events to connected WebSocket clients (per tenant).

        Time-window pattern (vs breach acknowledged pattern):
          - Positions are not "acknowledged" — they are continuous telemetry.
          - We track a high-water mark (_last_position_check) instead.
          - On reconnect, we read the last 30 seconds to catch up.
        """
        if self._conn is None or self._conn.is_closed():
            return

        from datetime import datetime, timezone, timedelta

        # On first call (or reconnect), look back 30 seconds to catch up.
        now_ts: datetime = await self._conn.fetchval("SELECT now()")
        since: datetime = self._last_position_check or (now_ts - timedelta(seconds=30))

        rows = await self._conn.fetch(
            """
            SELECT ap.asset_id, ap.tenant_id,
                   ST_X(ap.position) AS lon, ST_Y(ap.position) AS lat,
                   ap.altitude_m, ap.speed_knots, ap.course_deg,
                   ap.source::text AS source,
                   ap.recorded_at,
                   a.name, a.callsign, a.asset_type
            FROM asset_positions ap
            JOIN assets a ON a.id = ap.asset_id
            WHERE ap.received_at > $1
            ORDER BY ap.recorded_at ASC
            """,
            since,
        )

        # Advance the high-water mark regardless of whether rows were found.
        self._last_position_check = now_ts

        if not rows:
            return

        logger.debug("Broadcasting %d position update(s).", len(rows))
        for row in rows:
            await self._ws_manager.broadcast_to_tenant(
                tenant_id=str(row["tenant_id"]),
                message={
                    "type":       "live_position",
                    "asset_id":   str(row["asset_id"]),
                    "name":       row["name"],
                    "callsign":   row["callsign"],
                    "asset_type": row["asset_type"],
                    "source":     row["source"],
                    "lon":        row["lon"],
                    "lat":        row["lat"],
                    "altitude_m": row["altitude_m"],
                    "speed_knots":row["speed_knots"],
                    "course_deg": row["course_deg"],
                    "recorded_at":row["recorded_at"].isoformat(),
                },
            )

    async def _deliver_breach(self, event: dict) -> None:
        """Push a breach event to the WebSocket manager and mark acknowledged."""
        try:
            await self._ws_manager.broadcast_to_tenant(
                tenant_id=str(event["tenant_id"]),
                message={
                    "type": "breach_alert",
                    "seq": event["seq"],
                    "asset_id": str(event["asset_id"]),
                    "geofence_id": str(event["geofence_id"]),
                    "breach_type": event["breach_type"],
                    "detected_at": event["detected_at"].isoformat(),
                },
            )
            # Mark acknowledged only after successful delivery
            await self._conn.execute(
                "UPDATE breach_events SET acknowledged = true, "
                "acknowledged_at = now() WHERE id = $1",
                event["id"],
            )
        except Exception as exc:
            # Do not mark acknowledged if delivery failed.
            # Will be retried on next NOTIFY or next reconnect drain.
            logger.error("Failed to deliver breach event %s: %s", event["id"], exc)
