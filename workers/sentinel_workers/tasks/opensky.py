"""
SENTINEL — OpenSky ADS-B Ingest Task (Phase 3)

Polls the OpenSky Network REST API for aircraft positions over the Horn of
Africa theatre every 60 seconds. Maps ICAO24 transponder codes to SENTINEL
asset UUIDs via asset_feed_identifiers. Writes to asset_positions with
source='adsb'.

API: https://opensky-network.org/api/states/all
Auth: OAuth2 client credentials (free account, 4,000 credits/day).
      At 60s polling: 2 req/min × 1440 min × ~2 credits = ~5,760 credits/day.
      Register at: https://opensky-network.org/

HOA bounding box:
  lamin=-12.0  lomin=33.0  lamax=20.0  lomax=65.0
  (Gulf of Aden, Somalia, Ethiopia, Kenya, Yemen, Red Sea)

State vector array indices (from OpenSky API docs):
  0  icao24         ICAO24 transponder address (hex string)
  1  callsign       aircraft callsign (may be null)
  2  origin_country
  3  time_position  unix timestamp of last position update (may be null)
  4  last_contact   unix timestamp of last received message
  5  longitude      WGS84 longitude (may be null)
  6  latitude       WGS84 latitude (may be null)
  7  baro_altitude  barometric altitude in metres (may be null)
  8  on_ground      boolean
  9  velocity       ground speed in m/s (may be null)
  10 true_track     heading in degrees from north (may be null)
  11 vertical_rate  climb/sink rate m/s (may be null)
  ...

De-duplication:
  The position_dedup task handles multi-source dedup (adsb vs ais).
  This task writes all valid positions — superseded_by is populated later.

Rate limits:
  Anonymous: 400 credits/day (NOT SUFFICIENT for 60s polling).
  Authenticated free account: 4,000 credits/day (sufficient).
  Set OPENSKY_CLIENT_ID and OPENSKY_CLIENT_SECRET in worker env.

Environment variables:
  OPENSKY_CLIENT_ID      — OAuth2 client ID (from opensky account page)
  OPENSKY_CLIENT_SECRET  — OAuth2 client secret
  OPENSKY_TOKEN_URL      — defaults to https://opensky-network.org/api/login
  SENTINEL_DATABASE_URL  — direct PostgreSQL DSN (not PgBouncer)
"""

import logging
import os
import time
from datetime import datetime, timezone
from typing import Any

import asyncpg
import httpx

logger = logging.getLogger(__name__)

# ---------------------------------------------------------------------------
# HOA bounding box — Gulf of Aden, Somali coast, Yemen, Red Sea
# ---------------------------------------------------------------------------
_HOA_BBOX = {
    "lamin": -12.0,
    "lomin":  33.0,
    "lamax":  20.0,
    "lomax":  65.0,
}

_OPENSKY_STATES_URL = "https://opensky-network.org/api/states/all"
_OPENSKY_TOKEN_URL  = os.environ.get(
    "OPENSKY_TOKEN_URL",
    "https://auth.opensky-network.org/auth/realms/opensky-network/protocol/openid-connect/token",
)
_CLIENT_ID          = os.environ.get("OPENSKY_CLIENT_ID", "")
_CLIENT_SECRET      = os.environ.get("OPENSKY_CLIENT_SECRET", "")
_DATABASE_URL       = os.environ.get(
    "SENTINEL_DATABASE_URL",
    "postgresql://sentinel_worker:sentinel_dev_worker@postgres:5432/sentinel",
)

# m/s → knots conversion
_MS_TO_KNOTS = 1.94384


# ---------------------------------------------------------------------------
# OAuth2 token cache (module-level — reused across task invocations)
# ---------------------------------------------------------------------------
_token_cache: dict[str, Any] = {"access_token": None, "expires_at": 0.0}


async def _get_access_token(client: httpx.AsyncClient) -> str | None:
    """
    Obtain or refresh an OpenSky OAuth2 access token.

    OpenSky now uses OAuth2 client credentials flow (Basic auth is deprecated).
    Returns None if credentials are not configured — caller falls back to
    anonymous (rate-limited) access.
    """
    if not _CLIENT_ID or not _CLIENT_SECRET:
        return None

    now = time.time()
    if _token_cache["access_token"] and _token_cache["expires_at"] > now + 30:
        return _token_cache["access_token"]

    try:
        resp = await client.post(
            _OPENSKY_TOKEN_URL,
            data={
                "grant_type":    "client_credentials",
                "client_id":     _CLIENT_ID,
                "client_secret": _CLIENT_SECRET,
            },
            timeout=10.0,
        )
        resp.raise_for_status()
        data = resp.json()
        _token_cache["access_token"] = data["access_token"]
        _token_cache["expires_at"]   = now + data.get("expires_in", 3600)
        logger.debug("[opensky] OAuth2 token refreshed.")
        return _token_cache["access_token"]
    except Exception as exc:
        logger.warning("[opensky] Token refresh failed: %s — using anonymous.", exc)
        return None


async def _fetch_states(client: httpx.AsyncClient, token: str | None) -> list[list]:
    """
    Fetch current aircraft state vectors for the HOA bounding box.

    Returns the 'states' array from the API response, or [] on error.
    """
    headers = {}
    if token:
        headers["Authorization"] = f"Bearer {token}"

    try:
        resp = await client.get(
            _OPENSKY_STATES_URL,
            params=_HOA_BBOX,
            headers=headers,
            timeout=15.0,
        )
        if resp.status_code == 429:
            logger.warning("[opensky] Rate limited (429). Credit budget exhausted for today.")
            return []
        resp.raise_for_status()
        data = resp.json()
        return data.get("states") or []
    except httpx.HTTPStatusError as exc:
        logger.warning("[opensky] HTTP %d fetching states: %s", exc.response.status_code, exc)
        return []
    except Exception as exc:
        logger.error("[opensky] Failed to fetch states: %s", exc)
        return []


async def _resolve_icao24_to_asset(
    conn: asyncpg.Connection,
    icao24: str,
) -> tuple[str, str] | None:
    """
    Look up (asset_id, tenant_id) for an ICAO24 code in asset_feed_identifiers.
    Returns None if the aircraft is not a registered SENTINEL asset.
    """
    row = await conn.fetchrow(
        """
        SELECT asset_id::text, tenant_id::text
        FROM asset_feed_identifiers
        WHERE feed_type = 'adsb'
          AND feed_id   = $1
          AND is_active = true
        """,
        icao24.lower(),
    )
    return (row["asset_id"], row["tenant_id"]) if row else None


async def _write_position(
    conn:       asyncpg.Connection,
    asset_id:   str,
    tenant_id:  str,
    lon:        float,
    lat:        float,
    altitude_m: float | None,
    speed_knots: float | None,
    course_deg:  float | None,
    recorded_at: datetime,
) -> None:
    """Insert one ADS-B position into asset_positions."""
    await conn.execute(
        """
        INSERT INTO asset_positions (
            asset_id, tenant_id, position,
            altitude_m, speed_knots, course_deg,
            source, recorded_at, received_at
        ) VALUES (
            $1::uuid, $2::uuid,
            ST_SetSRID(ST_MakePoint($3, $4), 4326),
            $5, $6, $7,
            'adsb'::asset_source,
            $8, now()
        )
        ON CONFLICT DO NOTHING
        """,
        asset_id, tenant_id,
        lon, lat,
        altitude_m, speed_knots, course_deg,
        recorded_at,
    )


async def run_opensky_ingest() -> dict:
    """
    Core ingest logic — called by the Procrastinate task and directly testable.

    Returns a summary dict: { fetched, matched, written, skipped }.
    """
    conn = await asyncpg.connect(dsn=_DATABASE_URL)
    stats = {"fetched": 0, "matched": 0, "written": 0, "skipped": 0}

    try:
        async with httpx.AsyncClient() as client:
            token  = await _get_access_token(client)
            states = await _fetch_states(client, token)
            stats["fetched"] = len(states)

            if not states:
                return stats

            for sv in states:
                # Guard: skip if position is not available
                lon = sv[5]
                lat = sv[6]
                if lon is None or lat is None:
                    stats["skipped"] += 1
                    continue

                icao24 = (sv[0] or "").strip().lower()
                if not icao24:
                    stats["skipped"] += 1
                    continue

                resolved = await _resolve_icao24_to_asset(conn, icao24)
                if not resolved:
                    stats["skipped"] += 1
                    continue

                asset_id, tenant_id = resolved
                stats["matched"] += 1

                # recorded_at: use time_position if available, else last_contact, else now
                ts_unix = sv[3] or sv[4]
                recorded_at = (
                    datetime.fromtimestamp(ts_unix, tz=timezone.utc)
                    if ts_unix
                    else datetime.now(timezone.utc)
                )

                altitude_m   = sv[7]
                speed_ms     = sv[9]
                speed_knots  = round(speed_ms * _MS_TO_KNOTS, 2) if speed_ms is not None else None
                course_deg   = sv[10]

                await _write_position(
                    conn, asset_id, tenant_id,
                    lon, lat, altitude_m, speed_knots, course_deg,
                    recorded_at,
                )
                stats["written"] += 1

    finally:
        await conn.close()

    logger.info(
        "[opensky] Ingest complete — fetched=%d matched=%d written=%d skipped=%d",
        stats["fetched"], stats["matched"], stats["written"], stats["skipped"],
    )
    return stats
