# SENTINEL WS Listener Architecture — `ListenerChannel` Interface

**Document version:** Phase 3 pre-implementation spec  
**Status:** Interface defined, awaiting implementation  
**Replaces:** The single-connection `NotifyListener` in `ws/listener.py`

---

## Problem: Single-Connection Bottleneck

The Phase 1–2D `NotifyListener` serialises all channels through **one asyncpg connection and one lock**:

```
breach_channel   ──┐
position_channel ──┤──► _query_lock ──► asyncpg.Connection ──► ws_manager
route_channel    ──┘
```

This creates three failure modes under concurrent load:

1. **Starvation** — A slow `_handle_breach_notify` blocks `_handle_route_invalidation` from acquiring `_query_lock`, delaying route invalidation WS delivery.
2. **Head-of-line blocking** — If the NOTIFY connection drops and reconnects, all channels must drain before any individual channel resumes — even if only one channel had a backlog.
3. **Scalability ceiling** — Adding Phase 3 channels (AIS ingest confirmation, ADS-B polling result) to the same serialised connection compounds latency non-linearly.

---

## Solution: Per-Channel Dedicated Connections

Each channel gets its own asyncpg connection, its own drain coroutine, and its own reconnect loop. There is no shared lock. Channels are isolated — a breach notification and a route invalidation execute concurrently.

```
breach_channel   ──► BreachListenerChannel   ──► asyncpg.Connection₁ ──► ws_manager
position_channel ──► PositionListenerChannel ──► asyncpg.Connection₂ ──► ws_manager
route_channel    ──► RouteListenerChannel    ──► asyncpg.Connection₃ ──► ws_manager
```

---

## Interface: `ListenerChannel`

```python
import asyncio
import logging
from typing import Callable, Awaitable

import asyncpg

from sentinel.config import settings

logger = logging.getLogger(__name__)

_RECONNECT_INITIAL_DELAY = 1.0
_RECONNECT_MAX_DELAY     = 30.0


class ListenerChannel:
    """
    Abstract base for a single PostgreSQL NOTIFY listener channel.

    Each subclass:
      - Owns one dedicated asyncpg connection (not from the pool)
      - Registers exactly one LISTEN channel on that connection
      - Implements _drain() to read from the channel's backing table
      - Reconnects automatically with exponential backoff

    The connection is opened as sentinel_worker (BYPASSRLS) so _drain()
    can read across all tenants without RLS filtering.
    """

    #: PostgreSQL NOTIFY channel name — set by subclass
    channel_name: str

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
                delay = _RECONNECT_INITIAL_DELAY
            except (asyncpg.PostgresError, OSError, asyncio.TimeoutError) as exc:
                logger.warning(
                    "[%s] Disconnected: %s — reconnecting in %.1fs",
                    self.channel_name, exc, delay,
                )
                await asyncio.sleep(delay)
                delay = min(delay * 2, _RECONNECT_MAX_DELAY)

    async def stop(self) -> None:
        """Signal the channel to stop. Called during application shutdown."""
        self._running = False
        if self._conn and not self._conn.is_closed():
            await self._conn.close()

    async def _connect_and_listen(self) -> None:
        """Open dedicated connection, drain missed events, then listen."""
        self._conn = await asyncpg.connect(dsn=settings.database_url_listener)
        logger.info("[%s] Connected.", self.channel_name)

        try:
            await self._drain()  # drain missed events before registering LISTEN
            await self._conn.add_listener(self.channel_name, self._on_notify)
            logger.info("[%s] LISTEN registered.", self.channel_name)

            while self._running and not self._conn.is_closed():
                await asyncio.sleep(5)

        finally:
            if not self._conn.is_closed():
                await self._conn.close()

    def _on_notify(
        self,
        conn: asyncpg.Connection,
        pid: int,
        channel: str,
        payload: str,
    ) -> None:
        """asyncpg callback — schedule async handler on the event loop."""
        asyncio.ensure_future(self._handle(payload))

    async def _handle(self, payload: str) -> None:
        """
        Called on each NOTIFY. Payload is channel-specific JSON or empty.
        Subclasses call _drain() or use the payload directly.
        """
        await self._drain()

    async def _drain(self) -> None:
        """
        Read from the channel's backing table and deliver to ws_manager.
        Called on connect (drain missed events) and on each NOTIFY.

        Must be idempotent — calling _drain() twice must not double-deliver.
        Breach channel uses acknowledged=false pattern.
        Position channel uses high-water mark pattern.
        Route channel uses status='active' intersection pattern.
        """
        raise NotImplementedError
```

---

## `NotifyListenerManager` — Registry

```python
class NotifyListenerManager:
    """
    Holds a registry of ListenerChannel instances.
    Starts each as an independent asyncio task.
    Provides clean shutdown for all channels.
    """

    def __init__(self, ws_manager: "WebSocketManager") -> None:
        self._ws_manager = ws_manager
        self._channels: list[ListenerChannel] = []
        self._tasks:    list[asyncio.Task]     = []

    def register(self, channel: ListenerChannel) -> None:
        """Register a channel before start() is called."""
        self._channels.append(channel)

    async def start(self) -> None:
        """Start all registered channels as independent asyncio tasks."""
        for ch in self._channels:
            task = asyncio.create_task(ch.start(), name=f"listener:{ch.channel_name}")
            self._tasks.append(task)

    async def stop(self) -> None:
        """Stop all channels and cancel their tasks."""
        for ch in self._channels:
            await ch.stop()
        for task in self._tasks:
            task.cancel()
```

---

## Migration Plan: Existing `NotifyListener` → `ListenerChannel` Subclasses

The refactor is **additive, not destructive**. Steps:

### Step 1 — Extract subclasses from `NotifyListener`

Create three subclasses in `sentinel/ws/channels/`:

| Class | Channel | Backing Table | Pattern |
|---|---|---|---|
| `BreachListenerChannel` | `breach_channel` | `breach_events` | `acknowledged = false` |
| `PositionListenerChannel` | `position_channel` | `asset_positions` | high-water mark |
| `RouteListenerChannel` | `route_channel` | `active_routes` | `status = 'active'` + ST_DWithin |

Each subclass takes the corresponding `_drain_*` method from the existing `NotifyListener` verbatim. No logic changes.

### Step 2 — Replace `NotifyListener` instantiation in `app.py`

```python
# Before (Phase 1-2D)
listener = NotifyListener(ws_manager)
listener_task = asyncio.create_task(listener.start())

# After (Phase 3)
manager = NotifyListenerManager(ws_manager)
manager.register(BreachListenerChannel(ws_manager))
manager.register(PositionListenerChannel(ws_manager))
manager.register(RouteListenerChannel(ws_manager))
await manager.start()
app.state.listener_manager = manager
```

### Step 3 — Shutdown

```python
# Before
await listener.stop()
listener_task.cancel()

# After
await manager.stop()
```

### Step 4 — Add Phase 3 channels

With the registry pattern, adding AIS and ADS-B confirmation channels is one line each:

```python
manager.register(AisIngestChannel(ws_manager))    # Phase 3
manager.register(AdsbIngestChannel(ws_manager))   # Phase 3
```

---

## Deduplication Design

The multi-source deduplication worker runs as a Procrastinate task every 30 seconds.

```
For each asset with positions from >1 source within ±5 seconds:
    Sort positions by source priority: ais > gps_daemon > adsb > manual
    Keep highest-priority position — set superseded_by = winner.id on others
    Only non-superseded positions are used for live display
```

Source priority rationale:
- **AIS** — broadcasts continuously at 2–10s intervals, highest position accuracy for vessels
- **gps_daemon** — direct GPS hardware feed, sub-metre accuracy
- **ADS-B** — 1090 MHz transponder, accurate but 1–2s latency via OpenSky API
- **manual** — commander-entered position, lowest precision

The `BEFORE INSERT` trigger (`validate_asset_position`) is unchanged — deduplication is async, not a gate.

---

## Phase 3 Implementation Order

```
1. Apply migration 000032 (asset_feed_identifiers + superseded_by)
2. Implement ListenerChannel base class (sentinel/ws/channels/base.py)
3. Extract BreachListenerChannel, PositionListenerChannel, RouteListenerChannel
4. Update NotifyListenerManager registration in app.py
5. Verify: existing breach/position/route channels still work
6. Implement AIS ingest Procrastinate task (workers/sentinel_workers/tasks/ais_ingest.py)
7. Implement ADS-B ingest Procrastinate task (workers/sentinel_workers/tasks/adsb_ingest.py)
8. Implement deduplication task (workers/sentinel_workers/tasks/position_dedup.py)
9. Acceptance test: MMSI vessel on map from live AIS, ICAO24 aircraft from OpenSky
```

---

## Known Constraints

- **AISHub API** requires registration. Free tier: up to 5 concurrent connections, UDP broadcast format, NMEA 0183 AIS sentences. HOA maritime zone bounding box: `lon 40°E–65°E, lat -12°S–20°N`.
- **OpenSky Network API** — anonymous tier: 400 API credits/day (≈3 credits per bbox query). At 30-second polling: 2 queries/minute × 60 × 24 = 2,880/day. Requires an account for the full dataset.
- **MMSI format**: 9 digits. Maritime Mobile Service Identity. Vessel MMSI range: `200000000–799999999`. Base station: `0XXXXXXXXX`. Search-and-rescue: `9XXXXXXXXX`.
- **ICAO24**: 6 hex digits (24-bit ICAO address). Mode S transponder. HOA bbox for OpenSky: `lon 40.0–65.0, lat -12.0–20.0`.
