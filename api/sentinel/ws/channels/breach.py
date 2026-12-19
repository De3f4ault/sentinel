"""
SENTINEL — BreachListenerChannel

Subscribes to: breach_channel
Backing table: breach_events
Drain pattern: acknowledged = false (set to true after successful delivery)

On connect/reconnect, drains all unacknowledged breach events across all
tenants (BYPASSRLS connection). Each event is routed to connected commanders
via ws_manager.broadcast_to_tenant(tenant_id).

The acknowledged flag ensures exactly-once delivery across reconnects:
  - If we deliver and then crash before marking acknowledged: event is
    re-delivered on next reconnect. Commanders receive a duplicate alert.
    This is acceptable — duplicate breach alerts are safer than missed ones.
  - If we mark acknowledged before delivering: a crash loses the event.
    This ordering is never used.

NOTIFY payload: empty (wake-up only). All data comes from breach_events.
"""

import asyncio
import logging
from typing import TYPE_CHECKING

from sentinel.ws.channels.base import ListenerChannel

if TYPE_CHECKING:
    from sentinel.ws.manager import WebSocketManager

logger = logging.getLogger(__name__)


class BreachListenerChannel(ListenerChannel):
    """
    Delivers breach alerts to tenant-scoped WebSocket connections.

    Source: breach_events WHERE acknowledged = false
    Output: { type: 'breach_alert', seq, asset_id, geofence_id, breach_type, detected_at }
    """

    channel_name = "breach_channel"

    async def _drain(self) -> None:
        """
        Read and deliver all unacknowledged breach events.

        Called on every connect/reconnect (before LISTEN) and on each
        NOTIFY wake-up. Uses the acknowledged flag for idempotency.
        """
        if self._conn is None or self._conn.is_closed():
            return

        rows = await self._conn.fetch(
            """
            SELECT id, seq, tenant_id, asset_id, geofence_id,
                   breach_type, detected_at
            FROM breach_events
            WHERE acknowledged = false
            ORDER BY seq ASC
            """
        )

        if not rows:
            return

        logger.info("[breach_channel] Draining %d unacknowledged event(s).", len(rows))
        for row in rows:
            await self._deliver(dict(row))

    async def _deliver(self, event: dict) -> None:
        """
        Push one breach event to the WS manager and mark acknowledged.

        Delivery is attempted before marking acknowledged — a failed delivery
        leaves the event unacknowledged so it is retried on reconnect.
        """
        try:
            await self._ws_manager.broadcast_to_tenant(
                tenant_id=str(event["tenant_id"]),
                message={
                    "type":        "breach_alert",
                    "v":           1,
                    "seq":         event["seq"],
                    "asset_id":    str(event["asset_id"]),
                    "geofence_id": str(event["geofence_id"]),
                    "breach_type": event["breach_type"],
                    "detected_at": event["detected_at"].isoformat(),
                },
            )
            # Mark acknowledged only after successful delivery.
            await self._conn.execute(
                """
                UPDATE breach_events
                   SET acknowledged    = true,
                       acknowledged_at = now()
                 WHERE id = $1
                """,
                event["id"],
            )
        except Exception as exc:
            # Do not mark acknowledged on delivery failure.
            # Will be retried on next NOTIFY or next reconnect drain.
            logger.error(
                "[breach_channel] Failed to deliver event id=%s: %s",
                event["id"], exc,
            )
