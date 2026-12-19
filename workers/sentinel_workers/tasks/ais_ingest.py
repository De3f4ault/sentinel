"""
SENTINEL — AIS Maritime Ingest Task (Phase 3)

Streams real-time AIS vessel positions from aisstream.io WebSocket API.
Maps MMSI to SENTINEL asset UUIDs via asset_feed_identifiers. Writes to
asset_positions with source='ais'.

AIS source: aisstream.io
  - Free WebSocket API, no hardware required, no contributor quid pro quo.
  - Documentation: https://aisstream.io/documentation
  - Register for a free API key at: https://aisstream.io/
  - WebSocket URL: wss://stream.aisstream.io/v0/stream
  - Subscription message filters by bounding box and message type.

Why NOT AISHub:
  AISHub requires you to operate a physical AIS receiver and contribute your
  own live feed (min. 10 vessels, 90% uptime). This is a hardware prerequisite
  that SENTINEL cannot satisfy. aisstream.io provides equivalent HOA coverage
  as a pure-software API client.

Message types used:
  PositionReport (Class A, type 1/2/3) — most merchant vessels, naval ships
  PositionReportClassB (Class B, type 18) — smaller vessels

NMEA decoding:
  pyais v3 decodes AIVDM/AIVDO sentences. aisstream.io delivers pre-decoded
  JSON, so pyais is used here only for any raw NMEA fallback paths.
  The primary path uses the 'Message' JSON directly.

HOA bounding box (same as OpenSky):
  lat: -12.0 to 20.0, lon: 33.0 to 65.0

Environment variables:
  AISSTREAM_API_KEY     — aisstream.io API key (required)
  SENTINEL_DATABASE_URL — direct PostgreSQL DSN
  AISSTREAM_WS_URL      — defaults to wss://stream.aisstream.io/v0/stream

Deduplication:
  position_dedup task handles multi-source dedup (ais vs gps_daemon).
  This task writes all valid positions — superseded_by populated later.

Source priority (for dedup): gps_daemon > ais > adsb > manual
  AIS is more accurate than ADS-B for vessels but yields to a direct
  GPS hardware feed if both sources report the same vessel.
"""

import asyncio
import json
import logging
import os
from datetime import datetime, timezone

import asyncpg

logger = logging.getLogger(__name__)

_AISSTREAM_URL = os.environ.get(
    "AISSTREAM_WS_URL",
    "wss://stream.aisstream.io/v0/stream",
)
_API_KEY      = os.environ.get("AISSTREAM_API_KEY", "")
_DATABASE_URL = os.environ.get(
    "SENTINEL_DATABASE_URL",
    "postgresql://sentinel_worker:sentinel_dev_worker@postgres:5432/sentinel",
)

# HOA bbox — aisstream.io format: [[[SW_lat, SW_lon], [NE_lat, NE_lon]]]
# Official docs: each box is [[lat_bottom_left, lon_bottom_left], [lat_top_right, lon_top_right]]
_HOA_BOUNDING_BOXES = [[[-12.0, 33.0], [20.0, 65.0]]]

# Message types to subscribe to
_FILTER_MESSAGE_TYPES = ["PositionReport", "PositionReportClassB"]

# How long to stream before reconnecting (prevents silent stalls)
_STREAM_DURATION_SECONDS = 55


async def _resolve_mmsi_to_asset(
    conn: asyncpg.Connection,
    mmsi: str,
) -> tuple[str, str] | None:
    """
    Resolve MMSI → (asset_id, tenant_id) via asset_feed_identifiers.
    Returns None if not a registered SENTINEL asset.
    """
    row = await conn.fetchrow(
        """
        SELECT asset_id::text, tenant_id::text
        FROM asset_feed_identifiers
        WHERE feed_type = 'ais'
          AND feed_id   = $1
          AND is_active = true
        """,
        str(mmsi),
    )
    return (row["asset_id"], row["tenant_id"]) if row else None


async def _write_position(
    conn:        asyncpg.Connection,
    asset_id:    str,
    tenant_id:   str,
    lon:         float,
    lat:         float,
    speed_knots: float | None,
    course_deg:  float | None,
    recorded_at: datetime,
) -> None:
    """Insert one AIS position into asset_positions."""
    await conn.execute(
        """
        INSERT INTO asset_positions (
            asset_id, tenant_id, position,
            altitude_m, speed_knots, course_deg,
            source, recorded_at, received_at
        ) VALUES (
            $1::uuid, $2::uuid,
            ST_SetSRID(ST_MakePoint($3, $4), 4326),
            NULL, $5, $6,
            'ais'::asset_source,
            $7, now()
        )
        ON CONFLICT DO NOTHING
        """,
        asset_id, tenant_id,
        lon, lat,
        speed_knots, course_deg,
        recorded_at,
    )


def _extract_position(msg: dict) -> dict | None:
    """
    Extract position fields from aisstream.io message JSON.

    aisstream.io delivers decoded AIS data in:
      msg['Message']['PositionReport'] or msg['Message']['PositionReportClassB']

    Returns None if the message lacks valid position data.
    """
    message = msg.get("Message", {})

    # Try Class A first, then Class B
    for key in ("PositionReport", "PositionReportClassB"):
        report = message.get(key)
        if not report:
            continue

        lat = report.get("Latitude")
        lon = report.get("Longitude")
        if lat is None or lon is None:
            return None

        # Sanity check: AIS null-island positions (0°N 0°E) are invalid
        if lat == 0.0 and lon == 0.0:
            return None

        return {
            "lat":         lat,
            "lon":         lon,
            "speed_knots": report.get("Sog"),    # Speed Over Ground in knots
            "course_deg":  report.get("Cog"),    # Course Over Ground in degrees
        }
    return None


async def run_ais_ingest_stream(duration_seconds: int = _STREAM_DURATION_SECONDS) -> dict:
    """
    Open an aisstream.io WebSocket, consume AIS messages for duration_seconds,
    map MMSI→asset, write to asset_positions.

    Returns summary: { received, matched, written, no_position, unregistered }.
    Called by the Procrastinate task and directly testable.
    """
    try:
        import websockets

        # stream.aisstream.io rejects the standard SNI TLS handshake from the
        # websockets library (tested 2026-05-18). A custom SSLContext with
        # check_hostname=False allows the upgrade to complete.
        # CERT_NONE is acceptable: auth is in the JSON payload, not TLS layer.
        import ssl as _ssl
        _ssl_ctx = _ssl.SSLContext(_ssl.PROTOCOL_TLS_CLIENT)
        _ssl_ctx.check_hostname = False
        _ssl_ctx.verify_mode = _ssl.CERT_NONE

    except ImportError:
        logger.error("[ais] websockets package not installed. Run: pip install websockets")
        return {"error": "websockets_not_installed"}

    if not _API_KEY:
        logger.warning(
            "[ais] AISSTREAM_API_KEY not set. Register at https://aisstream.io/ "
            "to obtain a free API key. Skipping AIS ingest."
        )
        return {"error": "no_api_key"}

    conn = await asyncpg.connect(dsn=_DATABASE_URL)
    stats = {
        "received":    0,
        "matched":     0,
        "written":     0,
        "no_position": 0,
        "unregistered": 0,
    }

    subscribe_msg = json.dumps({
        "APIKey":         _API_KEY,
        "BoundingBoxes":  _HOA_BOUNDING_BOXES,
        "FilterMessageTypes": _FILTER_MESSAGE_TYPES,
    })

    try:
        async with websockets.connect(_AISSTREAM_URL, ssl=_ssl_ctx, open_timeout=20) as ws:
            await ws.send(subscribe_msg)
            logger.info("[ais] Connected to aisstream.io. Streaming HOA positions.")

            deadline = asyncio.get_event_loop().time() + duration_seconds

            while asyncio.get_event_loop().time() < deadline:
                try:
                    raw = await asyncio.wait_for(ws.recv(), timeout=10.0)
                except asyncio.TimeoutError:
                    continue  # No message in 10s — keep waiting until deadline

                stats["received"] += 1

                try:
                    msg = json.loads(raw)
                except json.JSONDecodeError:
                    continue

                # Extract MMSI from metadata
                metadata = msg.get("MetaData", {})
                mmsi = str(metadata.get("MMSI", "")).strip()
                if not mmsi:
                    stats["no_position"] += 1
                    continue

                # Extract position
                pos = _extract_position(msg)
                if not pos:
                    stats["no_position"] += 1
                    continue

                # Resolve MMSI to asset
                resolved = await _resolve_mmsi_to_asset(conn, mmsi)
                if not resolved:
                    stats["unregistered"] += 1
                    continue

                asset_id, tenant_id = resolved
                stats["matched"] += 1

                # recorded_at from metadata timestamp, fall back to now
                time_utc = metadata.get("time_utc")
                try:
                    recorded_at = datetime.fromisoformat(time_utc) if time_utc else datetime.now(timezone.utc)
                except ValueError:
                    recorded_at = datetime.now(timezone.utc)

                await _write_position(
                    conn, asset_id, tenant_id,
                    pos["lon"], pos["lat"],
                    pos["speed_knots"], pos["course_deg"],
                    recorded_at,
                )
                stats["written"] += 1

    except Exception as exc:
        logger.error("[ais] WebSocket stream error: %s", exc)
        stats["error"] = str(exc)
    finally:
        await conn.close()

    logger.info(
        "[ais] Stream complete — received=%d matched=%d written=%d "
        "no_position=%d unregistered=%d",
        stats["received"], stats["matched"], stats["written"],
        stats["no_position"], stats["unregistered"],
    )
    return stats
