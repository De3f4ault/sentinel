# Theatre Setup — Horn of Africa

> [!IMPORTANT]
> This document is the authoritative reference for standing up the Horn of Africa
> theatre. Every URL, bounding box, and coordinate used in the load scripts and
> the frontend map comes from here. If it's not in this document, it's not in the
> system.

## Theatre Constants

| Parameter | Value |
|---|---|
| Name | `horn_of_africa` |
| Centre | 46.0°E, 8.0°N |
| Default zoom | 5 |
| Bounding box | 33.0°E, 2.0°S → 52.0°E, 18.0°N |
| Countries | KE, SO, ET, DJ, ER |

These constants live in [`schema/theatre.env`](file:///home/de3f4ault/Desktop/Projects/sentinel/schema/theatre.env) — the single source of truth. Shell scripts source it. The Vite frontend reads it at build time. Nothing is hardcoded in two places.

## Coverage Area

The bounding box captures:

- **Somalia** — full coverage including Puntland and Jubaland
- **Ethiopia** — full coverage including the Ogaden
- **Kenya** — Northern Frontier District (NFD) and Nairobi
- **Djibouti** — full coverage including Camp Lemonnier vicinity
- **Eritrea** — full coverage including Massawa and Asmara
- **Gulf of Aden** — maritime chokepoint, Bab el-Mandeb strait
- **Western Indian Ocean** — Somali Basin piracy corridor

## Data Sources

### 1. OpenStreetMap — Road Networks and Infrastructure

**Source:** Geofabrik daily country extracts (no combined HOA extract exists)

| Country | URL | Approx. Size |
|---|---|---|
| Kenya | `https://download.geofabrik.de/africa/kenya-latest.osm.pbf` | ~200 MB |
| Somalia | `https://download.geofabrik.de/africa/somalia-latest.osm.pbf` | ~160 MB |
| Ethiopia | `https://download.geofabrik.de/africa/ethiopia-latest.osm.pbf` | ~200 MB |
| Djibouti | `https://download.geofabrik.de/africa/djibouti-latest.osm.pbf` | ~5 MB |
| Eritrea | `https://download.geofabrik.de/africa/eritrea-latest.osm.pbf` | ~15 MB |

**Merge strategy:** Download all five, merge with `osmium merge`, clip to bounding box with `osmium extract`, then ingest with `osm2pgsql`.

```bash
# Example — what load_osm.sh does internally
osmium merge \
    somalia-latest.osm.pbf ethiopia-latest.osm.pbf \
    kenya-latest.osm.pbf djibouti-latest.osm.pbf eritrea-latest.osm.pbf \
    -o horn-of-africa-merged.osm.pbf

osmium extract --bbox 33.0,-2.0,52.0,18.0 \
    horn-of-africa-merged.osm.pbf \
    -o horn-of-africa-clipped.osm.pbf

osm2pgsql --database sentinel --slim \
    --hstore --multi-geometry \
    horn-of-africa-clipped.osm.pbf
```

**Prerequisites:**
- `osmium-tool` — PBF merge and extract
- `osm2pgsql` — ingest into PostGIS

**Caching:** The merged PBF is cached in `data/osm/`. Re-running `load_osm.sh` only re-downloads if the cached file is older than 7 days.

---

### 2. Elevation — Copernicus DEM GLO-30

**Source:** AWS S3 public bucket `copernicus-dem-30m` (no registration required)

> [!NOTE]
> We use Copernicus DEM instead of SRTM because SRTM requires NASA Earthdata
> registration and an application token. Copernicus GLO-30 provides 30m
> resolution with anonymous access — operationally simpler for a dev setup.

```bash
# Example — what load_srtm.sh does internally (despite the name, uses Copernicus)
aws s3 cp s3://copernicus-dem-30m/ ./data/dem/ \
    --recursive \
    --no-sign-request \
    --exclude "*" \
    --include "Copernicus_DSM_COG_10_N0*_E03*" \
    --include "Copernicus_DSM_COG_10_N0*_E04*" \
    --include "Copernicus_DSM_COG_10_N0*_E05*" \
    --include "Copernicus_DSM_COG_10_N1*_E03*" \
    --include "Copernicus_DSM_COG_10_N1*_E04*" \
    --include "Copernicus_DSM_COG_10_N1*_E05*"
```

The glob patterns cover latitudes -2°S to 18°N and longitudes 33°E to 52°E — exactly the theatre bounding box.

**Prerequisites:**
- `aws` CLI (for S3 anonymous access)
- `raster2pgsql` (part of PostGIS, already in our container)

---

### 3. Administrative Boundaries — GADM v4.1

**Source:** UC Davis GADM v4.1 shapefiles (direct download, no registration)

| Country | ISO | URL |
|---|---|---|
| Kenya | KEN | `https://geodata.ucdavis.edu/gadm/gadm4.1/shp/gadm41_KEN_shp.zip` |
| Somalia | SOM | `https://geodata.ucdavis.edu/gadm/gadm4.1/shp/gadm41_SOM_shp.zip` |
| Ethiopia | ETH | `https://geodata.ucdavis.edu/gadm/gadm4.1/shp/gadm41_ETH_shp.zip` |
| Djibouti | DJI | `https://geodata.ucdavis.edu/gadm/gadm4.1/shp/gadm41_DJI_shp.zip` |
| Eritrea | ERI | `https://geodata.ucdavis.edu/gadm/gadm4.1/shp/gadm41_ERI_shp.zip` |

**Ingest:** `shp2pgsql -s 4326 gadm41_KEN_1.shp admin_boundaries | psql -d sentinel`

Admin levels provided:
- Level 0: Country outline
- Level 1: Regions/provinces
- Level 2: Districts/counties
- Level 3: Sub-districts (where available)

---

### 4. Threat Data — ACLED (Future: Phase 6)

> [!NOTE]
> ACLED data ingestion is Phase 6, not Phase 1. Documenting here for
> completeness — these are the parameters `load_acled.sh` will use.

**Source:** ACLED API v3 — requires free API key

**Query parameters for this theatre:**
```
region=1  (Eastern Africa)
iso=KEN:SOM:ETH:DJI:ERI
event_date=2023-01-01|2026-01-01
limit=0   (no limit)
```

---

## Map Rendering

**MapLibre GL JS** — open-source fork of Mapbox GL JS.

| Property | Value |
|---|---|
| Library | `maplibre-gl` (npm) |
| Token required | No |
| Tile source | OpenFreeMap (or self-hosted) |
| Style URL | `https://tiles.openfreemap.org/styles/liberty` |
| Air-gap ready | Yes — can point at local tile server |
| Telemetry | None |

The decision to use MapLibre over Mapbox GL JS is deliberate:
- No API token dependency — eliminates a runtime failure mode
- No Mapbox telemetry — suitable for defence context
- Air-gap ready — point `BASEMAP_STYLE` at a local tile server
- Same API surface as Mapbox GL JS — all examples translate 1:1

---

## Standing Up a New Theatre

To deploy SENTINEL for a different region:

1. Copy `schema/theatre.env` to `schema/theatre_${NAME}.env`
2. Update all constants: centre, zoom, bbox, countries, URLs
3. Verify Geofabrik publishes extracts for your countries
4. Verify Copernicus DEM covers your latitude range
5. Download GADM shapefiles for your ISO codes
6. Run `make load-theatre THEATRE=theatre_${NAME}.env`

The system is designed so that swapping theatres is a config change, not a code change.

---

## Load Script Execution Order

```
make load-theatre
  │
  ├── 1. load_gadm.sh    — admin boundaries (fast, ~50 MB total)
  ├── 2. load_srtm.sh    — elevation rasters (slow, ~2-4 GB)
  └── 3. load_osm.sh     — road networks    (slow, ~600-900 MB download)
```

GADM first because it is smallest and gives immediate visual feedback on the map.
Elevation second because it is needed for terrain-aware routing (Phase 5).
OSM last because it is the largest download and the longest ingest.

Each script is idempotent — safe to re-run. Each caches downloads in `data/`.
