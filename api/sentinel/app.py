"""
SENTINEL FastAPI application.

Lifespan:
    startup  → init connection pool, start NOTIFY listener
    shutdown → stop listener, close pool

Routes:
    POST /auth/login             → JWT authentication
    WS   /ws/alerts              → Real-time breach/position/route events (per-tenant)
    GET  /health                 → Liveness check
    *    /routes/*               → Phase 2D route planning
    *    /operations/*/routes    → Phase 2D per-operation route list
"""

import asyncio
import logging
from contextlib import asynccontextmanager

from fastapi import FastAPI, WebSocket, WebSocketDisconnect
from jose import JWTError

from sentinel.auth.jwt import decode_access_token
from sentinel.auth.login import router as auth_router
from sentinel.routes.assets import router as assets_router
from sentinel.routes.boundaries import router as boundaries_router
from sentinel.routes.geofences import router as geofences_router
from sentinel.routes.operations import router as operations_router
from sentinel.routes.routes import router as routes_router
from sentinel.routes.routes import op_routes_router
from sentinel.db.connection import close_pool, init_pool
from sentinel.ws.channels import (
    NotifyListenerManager,
    BreachListenerChannel,
    PositionListenerChannel,
    RouteListenerChannel,
)
from sentinel.ws.manager import WebSocketManager

logger = logging.getLogger(__name__)


@asynccontextmanager
async def lifespan(app: FastAPI):
    """Application lifespan — manages pool and per-channel NOTIFY listeners."""
    # Startup
    await init_pool()
    logger.info("Database pool initialised.")

    ws_manager = WebSocketManager()
    app.state.ws_manager = ws_manager

    # Phase 3: per-channel listener (replaces single-connection NotifyListener).
    # Each channel owns a dedicated direct asyncpg connection — no shared lock.
    listener_manager = NotifyListenerManager(ws_manager)
    listener_manager.register(BreachListenerChannel(ws_manager))
    listener_manager.register(PositionListenerChannel(ws_manager))
    listener_manager.register(RouteListenerChannel(ws_manager))
    await listener_manager.start()
    app.state.listener_manager = listener_manager
    logger.info("NOTIFY listener tasks started (breach, position, route).")

    yield

    # Shutdown
    await listener_manager.stop()
    await close_pool()
    logger.info("Shutdown complete.")


app = FastAPI(
    title="SENTINEL",
    description="Coalition C2 Platform — Real-time asset tracking and geofence enforcement",
    version="0.1.0",
    lifespan=lifespan,
)

# --- Routes ---
app.include_router(auth_router)
app.include_router(assets_router)
app.include_router(boundaries_router)
app.include_router(geofences_router)
app.include_router(operations_router)
app.include_router(routes_router)        # /routes/* (Phase 2D)
app.include_router(op_routes_router)     # /operations/{id}/routes (Phase 2D)


@app.get("/health", tags=["System"])
async def health():
    """Liveness probe."""
    return {
        "status": "ok",
        "ws_connections": app.state.ws_manager.active_connections,
    }


@app.websocket("/ws/alerts")
async def websocket_alerts(websocket: WebSocket):
    """
    Real-time breach alert WebSocket.

    Connect with: ws://host/ws/alerts?token=<JWT>

    On connection, the server validates the JWT and registers the client
    for the tenant specified in the token. Breach events for that tenant
    are pushed as JSON messages.
    """
    token = websocket.query_params.get("token")
    if not token:
        await websocket.close(code=4001, reason="Missing token")
        return

    try:
        payload = decode_access_token(token)
    except JWTError:
        await websocket.close(code=4001, reason="Invalid token")
        return

    tenant_id = payload.get("tenant_id")
    if not tenant_id:
        await websocket.close(code=4003, reason="JOC users use REST polling, not WebSocket")
        return

    ws_manager: WebSocketManager = websocket.app.state.ws_manager
    await ws_manager.connect(tenant_id, websocket)

    try:
        while True:
            # Keep connection alive — client can send pings or heartbeats
            await websocket.receive_text()
    except WebSocketDisconnect:
        pass
    finally:
        await ws_manager.disconnect(tenant_id, websocket)
