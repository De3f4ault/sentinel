#!/usr/bin/env bash
# ============================================================================
# SENTINEL — Targeted Sentinel-2 L2A Satellite Mosaic Download
#
# Downloads cloud-free Copernicus TCI (True Color Image) COGs from the AWS
# Open Data Registry for 12 key HOA operational areas, then mosaics them into
# a single Cloud Optimized GeoTIFF for local TiTiler serving.
#
# Licence:   Copernicus Open Access — fully open, any use including defence.
# Data:      Sentinel-2 L2A, Element84 earth-search STAC API (no auth)
# Source:    s3://sentinel-cogs  (AWS us-west-2 public bucket)
# Coverage:  12 priority locations × ~100x100km MGRS tile → ~1 GB download
#
# Prereqs:   curl, python3, gdalbuildvrt, gdal_translate (GDAL 3.1+)
#
# Usage:
#   bash infra/scripts/load_satellite.sh
#   make load-satellite
# ============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

DATA_DIR="$PROJECT_ROOT/data/sat"
TILES_DIR="$DATA_DIR/tiles"
MOSAIC_VRT="$DATA_DIR/mosaic.vrt"
MOSAIC_COG="$DATA_DIR/hoa-sentinel2-2025.tif"

mkdir -p "$TILES_DIR"

# STAC API — Element84 earth-search (public, no auth required)
STAC_SEARCH="https://earth-search.aws.element84.com/v1/search"

# Acquisition window — HOA dry season (lowest cloud cover across all zones)
DATE_START="2025-01-01T00:00:00Z"
DATE_END="2025-02-28T23:59:59Z"

# ---------------------------------------------------------------------------
# Priority operational areas — one MGRS tile (~100x100km) per location.
# Format: "name west south east north"
# Selected to cover the 12 most strategically significant HOA cities.
# ---------------------------------------------------------------------------
AREAS=(
  "addis_ababa   37.8   8.5   39.3   9.8"
  "nairobi       36.4  -1.8   38.0  -0.2"
  "mogadishu     44.7   1.5   46.2   2.8"
  "djibouti_city 42.5  11.0   44.0  12.3"
  "hargeisa      43.5   9.0   45.0  10.5"
  "mombasa       39.0  -4.5   40.5  -3.0"
  "kismaayo      41.8  -0.5   43.3   0.8"
  "berbera_port  44.5  10.2   46.0  11.5"
  "asmara        37.8  14.5   39.5  15.8"
  "dire_dawa     41.0   9.0   42.5  10.3"
  "garissa       39.0   0.0   40.5   1.5"
  "lodwar        35.0   2.5   36.5   4.0"
)

echo "======================================================"
echo "SENTINEL — Sentinel-2 L2A HOA Satellite Mosaic"
echo "Acquisition window: Jan–Feb 2025 (HOA dry season)"
echo "Targets: ${#AREAS[@]} operational areas"
echo "======================================================"
echo ""

DOWNLOADED=0
CACHED=0
FAILED=0

for area_str in "${AREAS[@]}"; do
  read -r name west south east north <<< "$area_str"
  OUT_PATH="$TILES_DIR/${name}.tif"

  if [[ -f "$OUT_PATH" ]]; then
    echo "  [$name] ✓ cached"
    CACHED=$((CACHED + 1))
    continue
  fi

  echo "  [$name] Querying STAC..."

  RESPONSE=$(curl -s --retry 3 --retry-delay 5 "$STAC_SEARCH" \
    -H "Content-Type: application/json" \
    -d "{
      \"collections\": [\"sentinel-2-l2a\"],
      \"bbox\": [$west, $south, $east, $north],
      \"datetime\": \"$DATE_START/$DATE_END\",
      \"query\": {\"eo:cloud_cover\": {\"lt\": 15}},
      \"limit\": 1
    }" 2>&1)

  # Verify the response is valid JSON before proceeding
  if ! echo "$RESPONSE" | python3 -c "import json,sys; json.load(sys.stdin)" 2>/dev/null; then
    echo "  [$name] ✗ STAC API error: $(echo "$RESPONSE" | head -c 200)"
    FAILED=$((FAILED + 1))
    continue
  fi

  # Extract visual/TCI asset URL and metadata.
  # Use STAC_JSON env var to pass data — avoids the bash stdin conflict where
  # `echo "$RESPONSE" | python3 - <<'PYEOF'` causes the heredoc (script source)
  # and the pipe (data) to both compete for python3's stdin. The heredoc wins,
  # so json.load(sys.stdin) receives empty input. Env var avoids this entirely.
  PARSED=$(STAC_JSON="$RESPONSE" python3 <<'PYEOF'
import json, os, sys
d = json.loads(os.environ["STAC_JSON"])
features = d.get("features", [])
if not features:
    sys.exit(1)
f = features[0]
assets = f.get("assets", {})
# 'visual' is the confirmed TCI asset key in element84 sentinel-2-l2a
for key in ["visual", "TCI", "true-color", "visual-jp2"]:
    if key in assets:
        href = assets[key]["href"]
        cloud = round(f["properties"].get("eo:cloud_cover", 99), 2)
        scene_id = f["id"]
        print(f"{href} {cloud} {scene_id}")
        sys.exit(0)
sys.exit(1)
PYEOF
  ) || true

  if [[ -z "$PARSED" ]]; then
    echo "  [$name] ✗ No visual asset in STAC result — skipping"
    FAILED=$((FAILED + 1))
    continue
  fi

  TCI_URL=$(echo "$PARSED" | awk '{print $1}')
  CLOUD=$(echo "$PARSED" | awk '{print $2}')
  SCENE_ID=$(echo "$PARSED" | awk '{print $3}')

  echo "  [$name] Scene: $SCENE_ID | Cloud: ${CLOUD}% | Downloading..."

  if curl -fL \
      --retry 3 \
      --retry-delay 10 \
      --progress-bar \
      -o "$OUT_PATH" \
      "$TCI_URL"; then
    SIZE=$(du -h "$OUT_PATH" | cut -f1)
    echo "  [$name] ✓ $SIZE"
    DOWNLOADED=$((DOWNLOADED + 1))
  else
    echo "  [$name] ✗ Download failed"
    rm -f "$OUT_PATH"
    FAILED=$((FAILED + 1))
  fi
done

echo ""
echo "Summary: $DOWNLOADED downloaded, $CACHED cached, $FAILED failed"

# ---------------------------------------------------------------------------
# Mosaic all downloaded tiles → single COG in EPSG:4326
# Use gdalwarp (not gdalbuildvrt) — it handles tiles in different UTM zones
# natively by reprojecting to the target SRS during mosaic creation.
# The HOA spans zones 36N, 37N, 37S, 38N — gdalbuildvrt cannot handle this.
# ---------------------------------------------------------------------------
mapfile -t TILE_ARRAY < <(find "$TILES_DIR" -name "*.tif" | sort)
TILE_COUNT=${#TILE_ARRAY[@]}

if [[ "$TILE_COUNT" -eq 0 ]]; then
  echo "ERROR: No tiles available for mosaic." >&2
  exit 1
fi

echo ""
echo "Reprojecting and mosaicking $TILE_COUNT tiles → EPSG:4326 COG..."
echo "Zones covered: 36N, 37N, 37S, 38N — gdalwarp handles all projections."
gdalwarp \
  -t_srs EPSG:4326 \
  -r bilinear \
  -of COG \
  -co COMPRESS=DEFLATE \
  -co BLOCKSIZE=512 \
  -co RESAMPLING=BILINEAR \
  -co OVERVIEWS=AUTO \
  -co NUM_THREADS=ALL_CPUS \
  "${TILE_ARRAY[@]}" \
  "$MOSAIC_COG"

FINAL_SIZE=$(du -h "$MOSAIC_COG" | cut -f1)

echo ""
echo "======================================================"
echo "Satellite mosaic complete"
echo "Output:   $MOSAIC_COG ($FINAL_SIZE)"
echo "Tiles:    $TILE_COUNT areas"
echo ""
echo "TiTiler endpoint (after make dev):"
echo "  http://localhost:3001/cog/tiles/{z}/{x}/{y}.png?url=file:///sat/hoa-sentinel2-2025.tif"
echo ""
echo "Set in .env to activate production path:"
echo "  VITE_SAT_TILES_URL=http://localhost:3001/cog/tiles/{z}/{x}/{y}.png?url=file:///sat/hoa-sentinel2-2025.tif"
echo "======================================================"
