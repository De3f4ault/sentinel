# SENTINEL Workers Dockerfile
# infra/docker/workers/Dockerfile
#
# Strategy: pre-compiled wheels only — no apt-get, no compiler.
# procrastinate[aiopg], shapely, pyproj all ship binary wheels for Python 3.12.
# libgdal is not needed until Phase 7 (imagery ingest) — deferred.

FROM python:3.12-slim

WORKDIR /app

COPY pyproject.toml .
COPY sentinel_workers/ sentinel_workers/

RUN pip install --no-cache-dir --only-binary=:all: -e ".[dev]" \
    || pip install --no-cache-dir -e ".[dev]"

# Procrastinate worker entry point.
CMD ["python", "-m", "procrastinate", "--app=sentinel_workers.app.app", "worker"]
