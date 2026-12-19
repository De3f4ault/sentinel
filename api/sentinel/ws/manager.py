"""
WebSocket connection manager — routes breach alerts by tenant.

Tracks connected WebSocket clients grouped by tenant_id. The NotifyListener
calls broadcast_to_tenant() to push breach events only to commanders of
the affected tenant.

Thread safety: All mutations use an asyncio lock. All methods are
coroutine-safe within a single event loop.
"""

import asyncio
import logging
from collections import defaultdict
from typing import Any

from starlette.websockets import WebSocket, WebSocketState

logger = logging.getLogger(__name__)


class WebSocketManager:
    """
    Per-tenant WebSocket connection tracking.

    Usage:
        manager = WebSocketManager()
        await manager.connect(tenant_id, websocket)
        await manager.broadcast_to_tenant(tenant_id, {"type": "breach_alert", ...})
        await manager.disconnect(tenant_id, websocket)
    """

    def __init__(self) -> None:
        self._connections: dict[str, set[WebSocket]] = defaultdict(set)
        self._lock = asyncio.Lock()

    async def connect(self, tenant_id: str, websocket: WebSocket) -> None:
        """Accept and register a WebSocket connection for a tenant."""
        await websocket.accept()
        async with self._lock:
            self._connections[tenant_id].add(websocket)
        logger.info(
            "WebSocket connected for tenant %s (%d total for tenant)",
            tenant_id,
            len(self._connections[tenant_id]),
        )

    async def disconnect(self, tenant_id: str, websocket: WebSocket) -> None:
        """Remove a WebSocket connection from tracking."""
        async with self._lock:
            self._connections[tenant_id].discard(websocket)
            if not self._connections[tenant_id]:
                del self._connections[tenant_id]
        logger.info("WebSocket disconnected for tenant %s", tenant_id)

    async def broadcast_to_tenant(
        self, tenant_id: str, message: dict[str, Any]
    ) -> None:
        """
        Send a JSON message to all connected clients for a tenant.

        Dead connections are pruned automatically. If no clients are connected
        for this tenant, the message is silently dropped — the breach_events
        table is the authoritative record, not WebSocket delivery.
        """
        async with self._lock:
            connections = list(self._connections.get(tenant_id, set()))

        if not connections:
            return

        dead: list[WebSocket] = []
        for ws in connections:
            try:
                if ws.client_state == WebSocketState.CONNECTED:
                    await ws.send_json(message)
                else:
                    dead.append(ws)
            except Exception:
                dead.append(ws)

        if dead:
            async with self._lock:
                for ws in dead:
                    self._connections.get(tenant_id, set()).discard(ws)

    @property
    def active_connections(self) -> int:
        """Total number of active WebSocket connections across all tenants."""
        return sum(len(conns) for conns in self._connections.values())
