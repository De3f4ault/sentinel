"""
SENTINEL Procrastinate Application Entry Point

This module defines the Procrastinate `App` instance that the worker process
uses as its registry. All task modules must be imported here so Procrastinate
can discover them.

Usage (via docker-compose or make dev):
    python -m procrastinate --app=sentinel_workers.app.app worker

Adding a new task:
    1. Create workers/sentinel_workers/tasks/your_task.py
    2. Decorate functions with @app.task(...)
    3. Import the module here: from sentinel_workers.tasks import your_task  # noqa: F401

Current task registry (Phase 3):
    opensky       — ADS-B ingest from OpenSky Network (60s periodic)
    ais_ingest    — AIS maritime ingest from aisstream.io (60s periodic)
    position_dedup — multi-source position deduplication (60s periodic)
"""

import logging
import os

import procrastinate

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s %(levelname)s %(name)s — %(message)s",
)

logger = logging.getLogger(__name__)

# ---------------------------------------------------------------------------
# Database URL — workers connect directly to PostgreSQL, not PgBouncer.
# Procrastinate uses LISTEN internally — requires a persistent session.
# ---------------------------------------------------------------------------

_database_url = os.environ.get(
    "SENTINEL_DATABASE_URL",
    "postgres://sentinel_worker:sentinel_dev_worker@postgres:5432/sentinel",
)

# procrastinate 3.x — PsycopgConnector uses psycopg3 (psycopg[binary])
# The DSN is passed at connector open time by the procrastinate worker CLI.
# We set PROCRASTINATE_DATABASE_URL so the CLI picks it up automatically.
os.environ.setdefault("PROCRASTINATE_DATABASE_URL", _database_url)

app = procrastinate.App(
    connector=procrastinate.PsycopgConnector(),
)

# ---------------------------------------------------------------------------
# Phase 3 task registration
# ---------------------------------------------------------------------------
from sentinel_workers.tasks import opensky as _opensky_module      # noqa: F401, E402
from sentinel_workers.tasks import ais_ingest as _ais_module       # noqa: F401, E402
from sentinel_workers.tasks import position_dedup as _dedup_module # noqa: F401, E402

import asyncio as _asyncio


@app.periodic(cron="*/1 * * * *")  # Every minute
@app.task(queue="feeds", name="opensky_ingest")
async def opensky_ingest_task(**kwargs) -> None:
    """Poll OpenSky Network for ADS-B aircraft positions over HOA.

    Procrastinate 3.x passes `timestamp` as a keyword argument to periodic
    tasks. **kwargs absorbs it without breaking the function signature.
    """
    await _opensky_module.run_opensky_ingest()


@app.periodic(cron="*/1 * * * *")  # Every minute
@app.task(queue="feeds", name="ais_ingest")
async def ais_ingest_task(**kwargs) -> None:
    """Stream AIS vessel positions from aisstream.io for HOA maritime zone.

    Procrastinate 3.x passes `timestamp` as a keyword argument to periodic
    tasks. **kwargs absorbs it without breaking the function signature.
    """
    await _ais_module.run_ais_ingest_stream()


@app.periodic(cron="*/1 * * * *")  # Every minute
@app.task(queue="feeds", name="position_dedup")
async def position_dedup_task(**kwargs) -> None:
    """Resolve multi-source position duplicates and mark superseded_by.

    Procrastinate 3.x passes `timestamp` as a keyword argument to periodic
    tasks. **kwargs absorbs it without breaking the function signature.
    """
    await _dedup_module.run_position_dedup()


# Phase 4 — ACLED/GTD threat layer + heatmap (original spec)
# from sentinel_workers.tasks import acled_import    # noqa: F401
# from sentinel_workers.tasks import gtd_import      # noqa: F401
# from sentinel_workers.tasks import heatmap_builder # noqa: F401

# Phase 5 — pgRouting terrain-aware re-optimisation  ✅ done (migration 000031, routes API)

# Phase 6 — Line-of-sight + change detection (original spec)
# from sentinel_workers.tasks import los_analysis    # noqa: F401

# Phase 7 — Imagery ingest (Sentinel-2 COG via TiTiler)
# from sentinel_workers.tasks import imagery_ingest  # noqa: F401

# Phase 8 — After-action review / replay engine
# from sentinel_workers.tasks import aar_replay      # noqa: F401

# Phase 9 — Security hardening + JOC read-only view
# (API gateway, rate limiting, JOC role enforcement)

logger.info(
    "Procrastinate app initialised. Task registry: opensky_ingest, ais_ingest, position_dedup."
)
