#!/usr/bin/env bash
# ============================================================================
# SENTINEL — Load OSM Road Network Data
#
# Downloads Geofabrik PBF extracts for all theatre countries, merges with
# osmium, clips to the theatre bounding box, and ingests into PostGIS via
# osm2pgsql. Idempotent — safe to re-run.
#
# Source:  schema/theatre.env (OSM_URL_* keys)
# Target:  planet_osm_* tables (managed by osm2pgsql)
# Prereqs: curl, osmium-tool, osm2pgsql
#
# Usage:
#   bash infra/scripts/load_osm.sh
#   make load-osm
# ============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

# ---------------------------------------------------------------------------
# Source theatre config
# ---------------------------------------------------------------------------
THEATRE_ENV="${THEATRE_ENV:-$PROJECT_ROOT/schema/theatre.env}"
if [[ ! -f "$THEATRE_ENV" ]]; then
  echo "ERROR: Theatre config not found at $THEATRE_ENV" >&2
  exit 1
fi
source "$THEATRE_ENV"

# ---------------------------------------------------------------------------
# Database connection
# ---------------------------------------------------------------------------
DB_HOST="${PGHOST:-localhost}"
DB_PORT="${PGPORT:-5434}"
DB_NAME="${PGDATABASE:-sentinel}"
DB_USER="${PGUSER:-sentinel_migration}"
export PGPASSWORD="${PGPASSWORD:-sentinel_dev_migration}"

DATA_DIR="$PROJECT_ROOT/data/osm"
mkdir -p "$DATA_DIR"

MERGED="$DATA_DIR/${THEATRE_NAME}-merged.osm.pbf"
CLIPPED="$DATA_DIR/${THEATRE_NAME}-clipped.osm.pbf"

# ---------------------------------------------------------------------------
# Download country PBFs
# ---------------------------------------------------------------------------
IFS=',' read -ra COUNTRIES <<< "$THEATRE_COUNTRIES"
PBF_FILES=()

for iso2 in "${COUNTRIES[@]}"; do
  VAR_NAME="OSM_URL_${iso2}"
  URL="${!VAR_NAME:-}"
  if [[ -z "$URL" ]]; then
    echo "WARN: No OSM_URL_${iso2} in theatre.env — skipping" >&2
    continue
  fi

  FILENAME="$(basename "$URL")"
  PBF_PATH="$DATA_DIR/$FILENAME"

  # Re-download if missing or older than 7 days
  if [[ ! -f "$PBF_PATH" ]] || [[ $(find "$PBF_PATH" -mtime +7 2>/dev/null) ]]; then
    echo "Downloading $iso2 from $URL ..."
    curl -fSL --retry 3 --retry-delay 10 -o "$PBF_PATH" "$URL"
  else
    echo "Using cached $PBF_PATH (< 7 days old)"
  fi

  PBF_FILES+=("$PBF_PATH")
done

if [[ ${#PBF_FILES[@]} -eq 0 ]]; then
  echo "ERROR: No PBF files to merge" >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# Merge
# ---------------------------------------------------------------------------
echo ""
echo "Merging ${#PBF_FILES[@]} country extracts ..."
osmium merge "${PBF_FILES[@]}" -o "$MERGED" --overwrite

echo "Merged file: $(du -h "$MERGED" | cut -f1)"

# ---------------------------------------------------------------------------
# Clip to theatre bounding box
# ---------------------------------------------------------------------------
echo "Clipping to bbox [$THEATRE_BBOX_WEST,$THEATRE_BBOX_SOUTH,$THEATRE_BBOX_EAST,$THEATRE_BBOX_NORTH] ..."
osmium extract \
  --bbox "$THEATRE_BBOX_WEST,$THEATRE_BBOX_SOUTH,$THEATRE_BBOX_EAST,$THEATRE_BBOX_NORTH" \
  "$MERGED" \
  -o "$CLIPPED" \
  --overwrite

echo "Clipped file: $(du -h "$CLIPPED" | cut -f1)"

# ---------------------------------------------------------------------------
# Ingest via osm2pgsql
# ---------------------------------------------------------------------------
echo ""
echo "Ingesting into PostGIS via osm2pgsql ..."
osm2pgsql \
  --host "$DB_HOST" \
  --port "$DB_PORT" \
  --database "$DB_NAME" \
  --username "$DB_USER" \
  --slim \
  --drop \
  --hstore \
  --multi-geometry \
  --number-processes "$(nproc)" \
  --cache 2048 \
  "$CLIPPED"

echo ""
echo "============================================"
echo "OSM load complete for theatre: $THEATRE_NAME"
echo "============================================"
