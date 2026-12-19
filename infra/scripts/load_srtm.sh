#!/usr/bin/env bash
# ============================================================================
# SENTINEL — Load Elevation Data (Copernicus DEM GLO-30)
#
# Downloads Copernicus DEM tiles covering the theatre bounding box from
# the public S3 bucket via HTTPS (no auth, no aws CLI required), merges
# them into a single Cloud Optimized GeoTIFF, and ingests into PostGIS.
#
# Source:  schema/theatre.env (bbox and DEM_S3_BUCKET)
# Target:  data/dem/hoa-dem.tif (for TiTiler)
#          elevation_rasters table (for API elevation queries)
# Prereqs: curl, gdalbuildvrt, gdal_translate (GDAL 3.1+), raster2pgsql
#
# Usage:
#   bash infra/scripts/load_srtm.sh
#   make load-dem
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

DEM_BUCKET="${DEM_S3_BUCKET:-copernicus-dem-30m}"
DATA_DIR="$PROJECT_ROOT/data/dem"
TILES_DIR="$DATA_DIR/tiles"
mkdir -p "$TILES_DIR"

# Final outputs
MERGED_VRT="$DATA_DIR/merged.vrt"
MERGED_COG="$DATA_DIR/hoa-dem.tif"   # used by TiTiler (verify-tiles gate)

# ---------------------------------------------------------------------------
# Compute tile coverage from bbox
# ---------------------------------------------------------------------------
# Copernicus tiles are named: Copernicus_DSM_COG_10_N{lat}_00_E{lon}_00_DEM.tif
# Tiles are 1°x1° — enumerate all lat/lon integer pairs in the bbox.

LAT_MIN=$(echo "$THEATRE_BBOX_SOUTH" | awk '{print int($1)}')
LAT_MAX=$(echo "$THEATRE_BBOX_NORTH" | awk '{print int($1)}')
LON_MIN=$(echo "$THEATRE_BBOX_WEST"  | awk '{print int($1)}')
LON_MAX=$(echo "$THEATRE_BBOX_EAST"  | awk '{print int($1)}')

echo "DEM tile coverage: lat [$LAT_MIN..$LAT_MAX] lon [$LON_MIN..$LON_MAX]"
echo "Estimated tiles: $(( (LAT_MAX - LAT_MIN + 1) * (LON_MAX - LON_MIN + 1) ))"
echo ""

# ---------------------------------------------------------------------------
# Download tiles from S3 (anonymous HTTPS — no aws CLI required)
# ---------------------------------------------------------------------------
DOWNLOADED=0

for lat in $(seq "$LAT_MIN" "$LAT_MAX"); do
  for lon in $(seq "$LON_MIN" "$LON_MAX"); do
    if [[ $lat -ge 0 ]]; then
      LAT_PREFIX="N$(printf '%02d' $lat)"
    else
      LAT_PREFIX="S$(printf '%02d' $(( -lat )) )"
    fi
    if [[ $lon -ge 0 ]]; then
      LON_PREFIX="E$(printf '%03d' $lon)"
    else
      LON_PREFIX="W$(printf '%03d' $(( -lon )) )"
    fi

    TILE_NAME="Copernicus_DSM_COG_10_${LAT_PREFIX}_00_${LON_PREFIX}_00_DEM"
    TILE_PATH="$TILES_DIR/${TILE_NAME}.tif"

    if [[ -f "$TILE_PATH" ]]; then
      DOWNLOADED=$((DOWNLOADED + 1))
      continue
    fi

    # Public HTTPS endpoint — no aws CLI required
    S3_URL="https://${DEM_BUCKET}.s3.amazonaws.com/${TILE_NAME}/${TILE_NAME}.tif"

    # curl returns non-zero on 403/404 (ocean tiles) — --fail flag handles this
    if curl -fsSL --retry 3 --retry-delay 5 -o "$TILE_PATH" "$S3_URL" 2>/dev/null; then
      DOWNLOADED=$((DOWNLOADED + 1))
      echo "  ✓ $TILE_NAME"
    else
      # Ocean tile or missing — not an error
      rm -f "$TILE_PATH"
    fi
  done
done

echo ""
echo "Downloaded/cached $DOWNLOADED tiles"

# Count actual files
TILE_COUNT=$(find "$TILES_DIR" -name "*.tif" | wc -l)
if [[ "$TILE_COUNT" -eq 0 ]]; then
  echo "ERROR: No DEM tiles found. Check internet access." >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# Build VRT mosaic + convert to Cloud Optimized GeoTIFF
# BIGTIFF=YES is required — the full HOA DEM exceeds the 4GB TIFF limit
# ---------------------------------------------------------------------------
echo "Building VRT from $TILE_COUNT tiles..."
gdalbuildvrt \
  -resolution highest \
  -r bilinear \
  "$MERGED_VRT" \
  "$TILES_DIR"/*.tif

echo "Converting to Cloud Optimized GeoTIFF (BIGTIFF — uncompressed HOA DEM > 4GB)..."
gdal_translate \
  -of COG \
  -co COMPRESS=DEFLATE \
  -co BLOCKSIZE=512 \
  -co RESAMPLING=BILINEAR \
  -co OVERVIEWS=AUTO \
  -co BIGTIFF=YES \
  "$MERGED_VRT" \
  "$MERGED_COG"

echo "DEM COG: $(du -h "$MERGED_COG" | cut -f1)"
echo "  → TiTiler will serve from: file:///dem/hoa-dem.tif"

# ---------------------------------------------------------------------------
# Ingest into PostGIS
# ---------------------------------------------------------------------------
echo ""
echo "Ingesting DEM into PostGIS elevation_rasters table..."
echo "(Requires PostgreSQL to be running on port $DB_PORT)"

if ! pg_isready -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME" 2>/dev/null; then
  echo "WARN: PostgreSQL not reachable — skipping PostGIS ingest."
  echo "      Run 'docker compose up postgres -d' then re-run this script to ingest."
else
  # Tile to 100x100 blocks for efficient querying
  raster2pgsql -d -s 4326 -t 100x100 -I -C -M \
    "$MERGED_COG" \
    public.elevation_rasters \
    | psql -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME" -q
  echo "PostGIS ingest complete."
fi

echo ""
echo "============================================"
echo "DEM load complete for theatre: $THEATRE_NAME"
echo "COG: $MERGED_COG"
echo "============================================"
