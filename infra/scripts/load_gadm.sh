#!/usr/bin/env bash
# ============================================================================
# SENTINEL — Load GADM Administrative Boundaries
#
# Downloads GADM v4.1 shapefiles for all theatre countries and ingests them
# into the PostGIS admin_boundaries table. Idempotent — safe to re-run.
#
# Source:  schema/theatre.env
# Target:  admin_boundaries table (public schema)
# Prereqs: unzip, ogr2ogr (GDAL), psql
#
# Usage:
#   bash infra/scripts/load_gadm.sh
#   make load-gadm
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
# shellcheck source=../../schema/theatre.env
source "$THEATRE_ENV"

# ---------------------------------------------------------------------------
# Database connection — use migration role for DDL/DML
# ---------------------------------------------------------------------------
DB_HOST="${PGHOST:-localhost}"
DB_PORT="${PGPORT:-5434}"
DB_NAME="${PGDATABASE:-sentinel}"
DB_USER="${PGUSER:-sentinel_migration}"
export PGPASSWORD="${PGPASSWORD:-sentinel_dev_migration}"

# ogr2ogr PG DSN — built once, reused per iteration
PG_DSN="PG:host=$DB_HOST port=$DB_PORT dbname=$DB_NAME user=$DB_USER password=$PGPASSWORD"

# ---------------------------------------------------------------------------
# ISO-3 mapping for GADM URLs
# ---------------------------------------------------------------------------
declare -A ISO3_MAP=(
  [KE]=KEN [SO]=SOM [ET]=ETH [DJ]=DJI [ER]=ERI
)

GADM_BASE="${GADM_BASE:-https://geodata.ucdavis.edu/gadm/gadm4.1/shp}"
DATA_DIR="$PROJECT_ROOT/data/gadm"
mkdir -p "$DATA_DIR"

# ---------------------------------------------------------------------------
# Download and extract
# ---------------------------------------------------------------------------
IFS=',' read -ra COUNTRIES <<< "$THEATRE_COUNTRIES"

for iso2 in "${COUNTRIES[@]}"; do
  iso3="${ISO3_MAP[$iso2]:-}"
  if [[ -z "$iso3" ]]; then
    echo "WARN: No ISO-3 mapping for '$iso2' — skipping" >&2
    continue
  fi

  ZIP_FILE="$DATA_DIR/gadm41_${iso3}_shp.zip"
  EXTRACT_DIR="$DATA_DIR/$iso3"

  # Download if missing or older than 30 days
  if [[ ! -f "$ZIP_FILE" ]] || [[ $(find "$ZIP_FILE" -mtime +30 2>/dev/null) ]]; then
    URL="$GADM_BASE/gadm41_${iso3}_shp.zip"
    echo "Downloading $iso3 from $URL ..."
    curl -fSL --retry 3 --retry-delay 5 -o "$ZIP_FILE" "$URL"
  else
    echo "Using cached $ZIP_FILE"
  fi

  # Extract
  if [[ ! -d "$EXTRACT_DIR" ]] || [[ "$ZIP_FILE" -nt "$EXTRACT_DIR" ]]; then
    echo "Extracting $iso3 ..."
    mkdir -p "$EXTRACT_DIR"
    unzip -o -q "$ZIP_FILE" -d "$EXTRACT_DIR"
  fi
done

# ---------------------------------------------------------------------------
# Ingest into PostGIS — ogr2ogr with -sql aliases GADM columns to our schema
# ---------------------------------------------------------------------------
echo ""
echo "Ingesting admin boundaries into PostGIS ..."

psql -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME" -c \
  "DELETE FROM admin_boundaries WHERE source = 'gadm';" 2>/dev/null || true

TOTAL=0

for iso2 in "${COUNTRIES[@]}"; do
  iso3="${ISO3_MAP[$iso2]:-}"
  [[ -z "$iso3" ]] && continue
  EXTRACT_DIR="$DATA_DIR/$iso3"

  for level in 0 1 2; do
    SHP="$EXTRACT_DIR/gadm41_${iso3}_${level}.shp"
    LAYER="gadm41_${iso3}_${level}"

    if [[ ! -f "$SHP" ]]; then
      echo "  SKIP  $iso3 level $level (shapefile not found)"
      continue
    fi

    echo "  LOAD  $iso3 level $level ..."

    # Actual GADM 4.1 shapefile column names (verified via ogrinfo):
    # Level 0: GID_0, COUNTRY
    # Level 1: GID_0, COUNTRY, GID_1, NAME_1, VARNAME_1, NL_NAME_1, ...
    # Level 2: GID_0, COUNTRY, GID_1, NAME_1, GID_2, NAME_2, ...
    # NAME_0 does not exist — country name is in COUNTRY at all levels.
    case $level in
      0) NAME_COLS="COUNTRY AS name_0, NULL AS name_1, NULL AS name_2" ;;
      1) NAME_COLS="COUNTRY AS name_0, NAME_1 AS name_1, NULL AS name_2" ;;
      2) NAME_COLS="COUNTRY AS name_0, NAME_1 AS name_1, NAME_2 AS name_2" ;;
    esac

    # Single ogr2ogr call — aliases GADM attribute columns to admin_boundaries schema.
    # Geometry is NOT listed in the SELECT — OGR passes shapefile geometry implicitly.
    # -nlt PROMOTE_TO_MULTI auto-promotes Polygon → MultiPolygon to match table type.
    ogr2ogr \
      -f "PostgreSQL" "$PG_DSN" \
      "$SHP" \
      -nln admin_boundaries \
      -append \
      -nlt MULTIPOLYGON \
      -nlt PROMOTE_TO_MULTI \
      -t_srs EPSG:4326 \
      -sql "SELECT
              ${NAME_COLS},
              ${level}    AS admin_level,
              '${iso3}'   AS iso_code,
              'gadm'      AS source
            FROM \"${LAYER}\"" \
      2>&1 || {
        echo "  WARN: ogr2ogr failed for $iso3 level $level — skipping" >&2
        continue
      }

    COUNT=$(psql -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME" -tAc \
      "SELECT count(*) FROM admin_boundaries WHERE iso_code = '$iso3' AND admin_level = $level;")
    TOTAL=$((TOTAL + COUNT))
    echo "         → $COUNT boundaries loaded"
  done
done

echo ""
echo "============================================"
echo "GADM load complete: $TOTAL total boundaries"
echo "============================================"
