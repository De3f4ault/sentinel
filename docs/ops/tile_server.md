# SENTINEL — Tile Server Operations

## Architecture Overview

Three raster data types, one container (TiTiler), one migration trigger:

```
DEV PATH (current)
  Satellite:  @geomatico/maplibre-cog-protocol → streams COGs direct from S3 in-browser
  Elevation:  Terrarium tiles from AWS S3 public endpoint (Mapzen/AWS)
  No tile server required.

PRODUCTION PATH (before first external demo)
  Satellite:  TiTiler → serves Copernicus Sentinel-2 L2A COG mosaic from local storage
  Elevation:  TiTiler → serves Copernicus DEM COG from local storage
  One TiTiler container eliminates both external S3 dependencies simultaneously.

PHASE 7 (change detection)
  Fresh Sentinel-2 acquisitions via Copernicus CDSE STAC API
  → same TiTiler container, date parameter exposed to frontend
  → temporal comparison of acquisitions for change detection
```

---

## Data Licensing

**Sentinel-2 L2A** — Copernicus Open Access Licence (EU Regulation No 377/2014).
Free access, free reproduction, free distribution, free adaptation.
Includes commercial and defence deployment. Attribution required.
Attribution text: `Sentinel-2 L2A © ESA · Copernicus Programme`

This is NOT the same as EOX Sentinel-2 cloudless (which is non-commercial only).
EOX is NOT used in SENTINEL. All satellite data comes directly from Copernicus.

---

## Migration Gate

**Trigger: before first external demonstration or network-disconnected deployment.**

Gate verification: `make verify-tiles`

Both satellite AND elevation tiles must be served locally before this gate passes.
"Mostly working" does not pass. Both data types, local, verified by the Makefile target.

---

## Sentinel-2 Acquisition — STAC Query

Satellite tiles are sourced from the AWS Public Dataset Registry (Element84 earth-search).
Data is identical to Copernicus CDSE — same L2A products, different access endpoint.

### HOA Acquisition Window — Seasonal Constraint

The Horn of Africa has distinct cloud cover patterns driven by the ITCZ:

| Region | Cloud season | Optimal acquisition window |
|---|---|---|
| Eritrea, Djibouti, N Somalia | Near-zero year-round (rain shadow) | Any month |
| N Ethiopia, Tigray | Low cloud, Oct–Apr better | Oct–Apr |
| S Ethiopia, Kenya | Long rains Mar–May, short rains Oct–Dec | **Jan–Feb, Jun–Sep** |
| Coastal Somalia | Variable, generally low | Jan–Mar best |

**Primary acquisition window: December–February** (dry season across all HOA zones).

### Recommended STAC Query

```bash
curl -s "https://earth-search.aws.element84.com/v1/search" \
  -H "Content-Type: application/json" \
  -d '{
    "collections": ["sentinel-2-l2a"],
    "bbox": [33.0, -2.0, 52.0, 18.0],
    "datetime": "2025-01-01T00:00:00Z/2025-02-28T23:59:59Z",
    "filter": {"op":"lt","args":[{"property":"eo:cloud_cover"},15]},
    "limit": 50,
    "sortby": [{"field":"properties.datetime","direction":"desc"}]
  }' | python3 -c "
import json, sys
d = json.load(sys.stdin)
for f in d['features']:
    print(f['id'], f['properties']['eo:cloud_cover'],
          f['assets']['visual']['href'])
"
```

### Practical Mosaic Approach — Northern and Southern Tiles Separately

The northern HOA (Eritrea, Djibouti, N Somalia) has near-zero cloud contamination year-round.
The southern HOA (S Ethiopia, Kenya border) is constrained to the dry season window.

Acquire northern tiles with a 12-month date range, southern tiles with the Dec–Feb window,
then mosaic with GDAL. This maximises coverage while minimising cloud artifacts.

```bash
# Northern tiles (unrestricted date range)
# bbox: [33, 8, 52, 18]
# datetime: any 12-month range
# cloud_cover < 15

# Southern tiles (dry season only)
# bbox: [33, -2, 52, 8]
# datetime: 2025-01-01/2025-02-28
# cloud_cover < 15
```

### Current Dev Scene (in map.js)

```
ID:       S2B_37NFG_20250228_0_L2A
Date:     2025-02-28
Cloud:    0.0001%
Coverage: MGRS 37NFG — southern Ethiopia / northern Kenya
URL:      https://sentinel-cogs.s3.us-west-2.amazonaws.com/
          sentinel-s2-l2a-cogs/37/N/FG/2025/2/S2B_37NFG_20250228_0_L2A/TCI.tif
```

---

## Tilemaker — Vector Tiles

Tilemaker converts the OSM PBF extract to MBTiles (OpenMapTiles schema).

**Input**: `data/osm/horn-of-africa-clipped.osm.pbf` (produced by `make load-osm`)
**Output**: `data/tiles/horn-of-africa.mbtiles`

```bash
tilemaker \
  --input  data/osm/horn-of-africa-clipped.osm.pbf \
  --output data/tiles/horn-of-africa.mbtiles \
  --config infra/tilemaker/config.json \
  --process infra/tilemaker/process.lua

sqlite3 data/tiles/horn-of-africa.mbtiles "SELECT count(*) FROM tiles;"
```

---

## TiTiler — Raster Tile Server

TiTiler serves both satellite COG mosaics and elevation COGs via XYZ endpoints.
One container, two data types, MIT licensed.

### Docker Compose Addition

```yaml
tiles:
  image: ghcr.io/developmentseed/titiler:latest
  container_name: sentinel-tiles
  restart: unless-stopped
  ports:
    - "3001:8000"
  volumes:
    - ./data/sat:/sat:ro
    - ./data/dem:/dem:ro
  environment:
    - CPL_VSIL_CURL_CACHE_SIZE=200000000
  networks:
    - sentinel-net
```

### Endpoints After Migration

| Data | Dev (current) | Production (TiTiler) |
|---|---|---|
| Satellite | `cog://https://sentinel-cogs.s3...TCI.tif` | `http://titiler:3001/cog/tiles/{z}/{x}/{y}.png?url=file:///sat/hoa-2024.tif` |
| Elevation (terrain) | `https://s3.amazonaws.com/elevation-tiles-prod/terrarium/{z}/{x}/{y}.png` | `http://titiler:3001/cog/tiles/{z}/{x}/{y}.png?url=file:///dem/hoa-dem.tif&encoding=terrarium` |

### MapLibre Source Change — Two Lines, Not One

> [!WARNING]
> "One URL change" is an oversimplification. The cog:// URL uses the `url` key in the source
> definition. TiTiler's XYZ endpoint uses the `tiles` array. These are different source
> spec keys. Update both `url`→`tiles` and the array format during migration.

```javascript
// DEV: cog:// protocol
map.addSource('sentinel2', {
  type:     'raster',
  url:      'cog://https://sentinel-cogs.s3.../TCI.tif',  // ← 'url' key
  tileSize: 256,
})

// PRODUCTION: TiTiler XYZ
map.addSource('sentinel2', {
  type:     'raster',
  tiles:    ['http://titiler:3001/cog/tiles/{z}/{x}/{y}.png?url=file:///sat/hoa-2024.tif'],  // ← 'tiles' array
  tileSize: 256,
})
```

In `map.js`, `SAT_URL` is controlled by `VITE_SAT_TILES_URL`. The source definition must
also change from `url:` to `tiles: [...]` at migration time. Update `addSatelliteLayer()`
in map.js accordingly when this migration is executed.

---

## Sentinel-2 Resolution Ceiling — Operational Limits

> [!IMPORTANT]
> Sentinel-2 provides 10m/pixel resolution. This is the hard ceiling for the satellite layer.

| Zoom | Resolution visible | What you can see |
|---|---|---|
| 3–8 | Country/regional | Coastlines, river systems, urban extent, terrain |
| 8–12 | Operational area | Road networks, major structures, vegetation |
| 12–14 | City/district | City blocks, airfields, port facilities |
| 14+ | Compound/tactical | **Resolution degrades. 10m pixels become visible.** |

**Compound walls, vehicle identification, and post-strike damage assessment require commercial
imagery (Maxar WorldView, Planet, Airbus OneAtlas) at 30cm–50cm resolution.**

This is a capability boundary, not a system failure. Document it in mission briefs.
Operators must know what the map can and cannot tell them.

For compound-level assessment: Phase 7 (planned) will integrate pre-processed GEE exports
from Sentinel-2 change detection runs, which provide temporal comparison at the available
10m resolution. This does not close the resolution gap — it adds temporal context at the
same resolution.

---

## Verification Checklist

Run `make verify-tiles` before any external demonstration.

- [ ] `data/sat/hoa-2024.tif` exists and is a valid COG
- [ ] `data/dem/hoa-dem.tif` exists and is a valid COG
- [ ] TiTiler container running at `localhost:3001`
- [ ] Satellite tile endpoint responds: `curl http://localhost:3001/cog/info?url=file:///sat/hoa-2024.tif`
- [ ] Elevation tile endpoint responds: `curl http://localhost:3001/cog/info?url=file:///dem/hoa-dem.tif`
- [ ] A rendered tile is valid PNG: `curl "http://localhost:3001/cog/tiles/6/40/32.png?url=file:///sat/hoa-2024.tif"`
- [ ] `VITE_SAT_TILES_URL` set in `.env` and pointing at TiTiler
- [ ] External URLs (`sentinel-cogs.s3.amazonaws.com`, `s3.amazonaws.com/elevation-tiles-prod`) removed or overridden
- [ ] Map renders correctly on a machine with no internet access
- [ ] Fonts load correctly (bundled via @fontsource, not CDN — ✓ already done)
- [ ] GADM boundaries load from local API (not external)
