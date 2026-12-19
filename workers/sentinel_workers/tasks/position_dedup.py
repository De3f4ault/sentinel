"""
SENTINEL — Position Deduplication Task (Phase 3)

Runs every 60 seconds. Finds asset_positions rows where two different sources
report the same asset within a ±5-second window, and marks the lower-priority
position as superseded by the higher-priority one.

Source priority (highest to lowest):
    1. gps_daemon — direct hardware GPS feed, sub-metre accuracy
    2. ais         — AIS VHF broadcast, ±10m accuracy for vessels
    3. adsb        — ADS-B transponder via OpenSky, 1-2s API latency
    4. manual      — commander-entered position, lowest precision
    5. simulated   — synthetic positions, always superseded by real data
    6. sigint      — signal intelligence position estimate

Rationale for gps_daemon > ais:
    A direct GPS hardware feed is sub-metre accuracy at <1s latency.
    AIS broadcasts at 2-10s intervals with ±10m typical accuracy.
    When a vessel has both a GPS daemon and an AIS transponder, the GPS
    daemon position is authoritative.

De-duplication semantics:
    - Only non-superseded positions (superseded_by IS NULL) are considered.
    - Positions are paired: same asset, different source, within ±5s.
    - The lower-priority position in each pair gets superseded_by = winner.id
    - Where both positions have equal priority (same source — shouldn't happen
      in normal operation), the newer recorded_at wins.
    - The task does NOT delete rows — deletion is handled by the retention
      policy task (purges superseded rows older than 90 days).

Database:
    superseded_by is a plain bigint (no FK) because asset_positions has a
    composite PK (id, recorded_at) that prevents a self-referential FK.
    See migration 000032 for the full rationale.

Environment variables:
    SENTINEL_DATABASE_URL — direct PostgreSQL DSN
    DEDUP_WINDOW_SECONDS  — time window for pairing (default: 5)
    DEDUP_BATCH_LIMIT     — max pairs to process per run (default: 500)
"""

import logging
import os
from datetime import datetime, timezone

import asyncpg

logger = logging.getLogger(__name__)

_DATABASE_URL       = os.environ.get(
    "SENTINEL_DATABASE_URL",
    "postgresql://sentinel_worker:sentinel_dev_worker@postgres:5432/sentinel",
)
_DEDUP_WINDOW_SEC   = int(os.environ.get("DEDUP_WINDOW_SECONDS", "5"))
_DEDUP_BATCH_LIMIT  = int(os.environ.get("DEDUP_BATCH_LIMIT", "500"))

# Source priority — lower number = higher priority = wins dedup
_SOURCE_PRIORITY: dict[str, int] = {
    "gps_daemon": 1,
    "ais":        2,
    "adsb":       3,
    "manual":     4,
    "simulated":  5,
    "sigint":     6,
}


def _winner_loser(
    id_a:      int,
    source_a:  str,
    rec_at_a:  datetime,
    id_b:      int,
    source_b:  str,
    rec_at_b:  datetime,
) -> tuple[int, int]:
    """
    Given two positions for the same asset, return (winner_id, loser_id).
    Winner has higher source priority; ties broken by newer recorded_at.
    """
    pri_a = _SOURCE_PRIORITY.get(source_a, 99)
    pri_b = _SOURCE_PRIORITY.get(source_b, 99)

    if pri_a < pri_b:
        return id_a, id_b
    if pri_b < pri_a:
        return id_b, id_a
    # Same priority: newer wins
    return (id_a, id_b) if rec_at_a >= rec_at_b else (id_b, id_a)


async def run_position_dedup() -> dict:
    """
    Deduplication core — find position pairs, mark superseded ones.

    Returns summary: { pairs_found, superseded, errors }.
    Called by the Procrastinate task and directly testable.
    """
    conn = await asyncpg.connect(dsn=_DATABASE_URL)
    stats = {"pairs_found": 0, "superseded": 0, "errors": 0}

    try:
        # Find pairs: same asset, different source, within ±window, neither superseded
        # Limit to a batch to avoid long-running transactions on busy tables.
        pairs = await conn.fetch(
            f"""
            SELECT
                a.id          AS id_a,
                a.source::text AS source_a,
                a.recorded_at  AS rec_at_a,
                b.id          AS id_b,
                b.source::text AS source_b,
                b.recorded_at  AS rec_at_b
            FROM asset_positions a
            JOIN asset_positions b ON (
                a.asset_id = b.asset_id
                AND a.id    < b.id           -- avoid symmetric duplicates
                AND a.source != b.source     -- different sources only
                AND ABS(EXTRACT(EPOCH FROM (a.recorded_at - b.recorded_at)))
                    <= {_DEDUP_WINDOW_SEC}
                AND a.superseded_by IS NULL
                AND b.superseded_by IS NULL
            )
            ORDER BY a.id ASC          -- oldest pairs first; prevents new-pair starvation
            LIMIT {_DEDUP_BATCH_LIMIT}
            """,
        )

        stats["pairs_found"] = len(pairs)
        if not pairs:
            return stats

        logger.info("[dedup] Found %d position pair(s) to resolve.", len(pairs))

        # Process each pair — update the loser in a single statement per pair
        for pair in pairs:
            try:
                winner_id, loser_id = _winner_loser(
                    pair["id_a"],  pair["source_a"],  pair["rec_at_a"],
                    pair["id_b"],  pair["source_b"],  pair["rec_at_b"],
                )
                await conn.execute(
                    """
                    UPDATE asset_positions
                       SET superseded_by = $1
                     WHERE id            = $2
                       AND superseded_by IS NULL
                    """,
                    winner_id,
                    loser_id,
                )
                stats["superseded"] += 1
            except Exception as exc:
                logger.error(
                    "[dedup] Error processing pair (%s, %s): %s",
                    pair["id_a"], pair["id_b"], exc,
                )
                stats["errors"] += 1

    finally:
        await conn.close()

    logger.info(
        "[dedup] Complete — pairs=%d superseded=%d errors=%d",
        stats["pairs_found"], stats["superseded"], stats["errors"],
    )
    return stats
