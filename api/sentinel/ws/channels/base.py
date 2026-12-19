"""
SENTINEL — ListenerChannel ABC + NotifyListenerManager

CRITICAL CONSTRAINT: DIRECT CONNECTION, NOT PGBOUNCER
------------------------------------------------------
PostgreSQL LISTEN/NOTIFY is session-scoped. PgBouncer in transaction pooling
mode may reassign the underlying server connection between transactions, which
silently drops active LISTEN registrations with no error.

Every ListenerChannel instance MUST connect via DATABASE_URL_LISTENER which
points directly to PostgreSQL (bypassing PgBouncer). Never use the pool URL.

This is enforced by connecting with settings.database_url_listener (not
settings.database_url) in _connect_and_listen(). There is no pool involvement.

ARCHITECTURE OVERVIEW
---------------------
Each ListenerChannel:
  - Owns exactly one asyncpg connection (dedicated, not from pool)
  - Subscribes to exactly one PostgreSQL NOTIFY channel
  - Implements _drain() to consume its channel-specific backing table
  - Reconnects automatically with exponential backoff on any failure

The NotifyListenerManager holds a registry of ListenerChannel instances.
Each channel runs as an independent asyncio task — there is no shared lock.
A slow breach drain does not block a route invalidation notification.

Concurrency model: asyncio cooperative multitasking. Each channel's handler
is scheduled via asyncio.ensure_future() in the asyncpg callback. The handler
must not block the event loop — all DB work uses await.

DRAIN-ON-RECONNECT PATTERN
---------------------------
On every connect (initial and reconnect), each channel calls _drain() before
registering LISTEN. This ensures events that fired while the channel was
disconnected are not lost. Each channel's backing table has a mechanism to
identify undelivered events:

  breach_events    → acknowledged = false
  asset_positions  → recorded_at > _last_position_check (high-water mark)
  active_routes    → status = 'active' intersected with threat geometry
"""

import asyncio
import logging
from abc import ABC, abstractmethod
from typing import TYPE_CHECKING

import asyncpg

from sentinel.config import settings

if TYPE_CHECKING:
    from sentinel.ws.manager import WebSocketManager

logger = logging.getLogger(__name__)

_RECONNECT_INITIAL_DELAY: float = 1.0
_RECONNECT_MAX_DELAY:     float = 30.0


class ListenerChannel(ABC):
    """
    Abstract base for a single PostgreSQL NOTIFY listener channel.

    Subclass contract:
      1. Set class attribute ``channel_name`` to the PostgreSQL channel string.
      2. Implement ``_drain()``: reads from the channel's backing table and
         delivers events to ``self._ws_manager``. Must be idempotent.

    The ``_handle(payload)`` method calls ``_drain()`` by default. Subclasses
    may override ``_handle()`` to use the NOTIFY payload directly (e.g. for
    targeted queries) before or instead of a full drain.
    """

    #: PostgreSQL NOTIFY channel name — must be set by each subclass.
    channel_name: str

    def __init__(self, ws_manager: "WebSocketManager") -> None:
        self._ws_manager   = ws_manager
        self._conn: asyncpg.Connection | None = None
        self._running      = False

    # ------------------------------------------------------------------
    # Lifecycle
    # ------------------------------------------------------------------

    async def start(self) -> None:
        """
        Start the channel listener loop.

        Runs indefinitely, reconnecting on any failure with exponential backoff.
        Designed to be launched as a background asyncio task:

            task = asyncio.create_task(channel.start(), name=f"ch:{channel.channel_name}")
        """
        self._running = True
        delay = _RECONNECT_INITIAL_DELAY

        while self._running:
            try:
                await self._connect_and_listen()
                # Clean exit (stop() called) — reset delay and fall through to loop check.
                delay = _RECONNECT_INITIAL_DELAY
            except (asyncpg.PostgresError, OSError, asyncio.TimeoutError) as exc:
                if not self._running:
                    break  # stop() was called concurrently — don't retry
                logger.warning(
                    "[%s] Listener disconnected: %s — reconnecting in %.1fs.",
                    self.channel_name, exc, delay,
                )
                await asyncio.sleep(delay)
                delay = min(delay * 2, _RECONNECT_MAX_DELAY)

    async def stop(self) -> None:
        """Signal the channel to stop and close its connection."""
        self._running = False
        if self._conn is not None and not self._conn.is_closed():
            await self._conn.close()

    # ------------------------------------------------------------------
    # Internal — connection + listen loop
    # ------------------------------------------------------------------

    async def _connect_and_listen(self) -> None:
        """
        Open a dedicated direct connection (bypasses PgBouncer), drain any
        missed events, register LISTEN, then idle until stop() or disconnect.

        Connection is opened as sentinel_worker (BYPASSRLS) so _drain() can
        read across all tenants without RLS filtering.
        """
        self._conn = await asyncpg.connect(dsn=settings.database_url_listener)
        logger.info("[%s] Connected (direct, BYPASSRLS).", self.channel_name)

        try:
            # Drain before LISTEN — catch events that fired during downtime.
            await self._drain()

            await self._conn.add_listener(self.channel_name, self._on_notify)
            logger.info("[%s] LISTEN registered.", self.channel_name)

            # Keep alive — asyncpg callbacks will fire _on_notify as NOTIFYs arrive.
            while self._running and not self._conn.is_closed():
                await asyncio.sleep(5)

        finally:
            if not self._conn.is_closed():
                await self._conn.close()

    # ------------------------------------------------------------------
    # asyncpg callback — must be synchronous (asyncpg requirement)
    # ------------------------------------------------------------------

    def _on_notify(
        self,
        conn:    asyncpg.Connection,
        pid:     int,
        channel: str,
        payload: str,
    ) -> None:
        """
        asyncpg fires this synchronously on the event loop thread when a
        NOTIFY arrives. Schedule the async handler without blocking.

        payload is a string sent by the NOTIFY statement. May be empty.
        """
        asyncio.ensure_future(self._handle(payload))

    # ------------------------------------------------------------------
    # Overridable handler
    # ------------------------------------------------------------------

    async def _handle(self, payload: str) -> None:
        """
        Called on each NOTIFY. Default implementation calls _drain().

        Subclasses may override to use the payload (e.g. targeted ST_DWithin
        query with threat coordinates from the payload) before falling back
        to a full drain when the payload cannot be parsed.
        """
        if self._conn is None or self._conn.is_closed():
            return
        await self._drain()

    # ------------------------------------------------------------------
    # Abstract — must be implemented by each channel
    # ------------------------------------------------------------------

    @abstractmethod
    async def _drain(self) -> None:
        """
        Read undelivered events from the channel's backing table and push
        to self._ws_manager.

        Called:
          1. On connect/reconnect (before LISTEN) — to catch missed events.
          2. On each NOTIFY (via _handle) — to deliver new events.

        Must be idempotent. Calling _drain() twice must not double-deliver.
        Each subclass uses a table-specific mechanism to track delivery state:
          - breach_events:   acknowledged = false flag
          - asset_positions: high-water mark timestamp (_last_position_check)
          - active_routes:   status-based intersection filter
        """
        ...


# ---------------------------------------------------------------------------
# Manager
# ---------------------------------------------------------------------------

class NotifyListenerManager:
    """
    Registry for ListenerChannel instances.

    Each channel runs as an independent asyncio task. Adding channels is
    additive — the old single-connection NotifyListener is replaced by
    registering each of its channel handlers as a separate ListenerChannel.

    Usage in app.py lifespan:

        manager = NotifyListenerManager(ws_manager)
        manager.register(BreachListenerChannel(ws_manager))
        manager.register(PositionListenerChannel(ws_manager))
        manager.register(RouteListenerChannel(ws_manager))
        await manager.start()
        app.state.listener_manager = manager

        yield

        await manager.stop()
    """

    def __init__(self, ws_manager: "WebSocketManager") -> None:
        self._ws_manager = ws_manager
        self._channels: list[ListenerChannel]  = []
        self._tasks:    list[asyncio.Task]     = []

    def register(self, channel: ListenerChannel) -> None:
        """Register a channel. Must be called before start()."""
        self._channels.append(channel)

    async def start(self) -> None:
        """Start all registered channels as independent asyncio tasks."""
        for ch in self._channels:
            task = asyncio.create_task(
                ch.start(),
                name=f"sentinel:listener:{ch.channel_name}",
            )
            self._tasks.append(task)
        logger.info(
            "NotifyListenerManager started %d channel(s): %s",
            len(self._channels),
            ", ".join(ch.channel_name for ch in self._channels),
        )

    async def stop(self) -> None:
        """Stop all channels gracefully, then cancel their tasks."""
        for ch in self._channels:
            try:
                await ch.stop()
            except Exception as exc:  # noqa: BLE001
                logger.warning("Error stopping channel %s: %s", ch.channel_name, exc)

        for task in self._tasks:
            task.cancel()

        if self._tasks:
            await asyncio.gather(*self._tasks, return_exceptions=True)

        logger.info("NotifyListenerManager stopped all channels.")
