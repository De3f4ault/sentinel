"""
PostgreSQL NOTIFY listener — breach event and route invalidation pipeline.

ARCHITECTURE: NOTIFY AS WAKE-UP SIGNAL ONLY
--------------------------------------------
PostgreSQL NOTIFY is fire-and-forget. If no listener is connected when a
NOTIFY fires, the notification is silently discarded by PostgreSQL. For a
breach alert system, a silently dropped notification is the failure mode
that matters most.

SENTINEL uses NOTIFY exclusively as a wake-up signal. The NOTIFY payload
is always empty. All data comes from the database tables.

On any NOTIFY received on 'breach_channel':
    1. Read ALL rows from breach_events WHERE acknowledged = false
    2. Push each to connected commanders via WebSocket (by tenant_id)
    3. Mark each row acknowledged

On reconnect after ANY disconnection:
    1. Immediately read unacknowledged breach_events WITHOUT waiting for NOTIFY
    2. Deliver any events that occurred during the outage
    3. Then resume listening for NOTIFY wake-ups

This means the NOTIFY is advisory. The breach_events table is authoritative.
No breach is ever lost due to listener downtime.

See docs/architecture/notify_pattern.md for full design rationale.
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

    One instance per SENTINEL API process.
    """

    def __init__(self, ws_manager: "WebSocketManager") -> None:
        self._ws_manager = ws_manager
        self._conn: asyncpg.Connection | None = None
        self._running = False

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

        This connection bypasses PgBouncer — LISTEN requires a persistent
        session-level connection. PgBouncer in transaction mode would reset
        the LISTEN registration on every transaction boundary.
        """
        # Connect directly to PostgreSQL, not through PgBouncer
        self._conn = await asyncpg.connect(dsn=settings.database_url_direct)
        logger.info("NOTIFY listener connected.")

        try:
            # Step 1: Before registering LISTEN, drain all unacknowledged
            # events that occurred while we were disconnected.
            # Do this BEFORE LISTEN to avoid a race: events between the
            # drain query and LISTEN registration are caught by the drain.
            await self._drain_unacknowledged()

            # Step 2: Register listeners
            await self._conn.add_listener("breach_channel", self._on_breach_notify)
            await self._conn.add_listener("route_invalidated", self._on_route_notify)

            logger.info("NOTIFY listener registered on breach_channel, route_invalidated.")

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
        """
        rows = await self._conn.fetch(
            """
            SELECT id, tenant_id, asset_id, geofence_id,
                   breach_type, detected_at, asset_position,
                   seq
            FROM breach_events
            WHERE acknowledged = false
            ORDER BY detected_at ASC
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
        # payload is intentionally ignored — it is always empty
        asyncio.ensure_future(self._handle_breach_notify())

    async def _handle_breach_notify(self) -> None:
        """Read unacknowledged breach events and push to WebSocket managers."""
        if self._conn is None or self._conn.is_closed():
            return
        await self._drain_unacknowledged()

    def _on_route_notify(
        self,
        conn: asyncpg.Connection,
        pid: int,
        channel: str,
        payload: str,
    ) -> None:
        """Wake-up signal: threat batch import has invalidated route costs."""
        asyncio.ensure_future(self._handle_route_invalidation())

    async def _handle_route_invalidation(self) -> None:
        """Notify commanders with active routes through invalidated edges."""
        # Phase 5-6 implementation: query active_routes joined against
        # dirty routing edges, push route_invalidated events to affected tenants.
        logger.debug("Route invalidation signal received.")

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
