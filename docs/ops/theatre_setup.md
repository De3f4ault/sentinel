# SENTINEL — Theatre Setup Reference
> Horn of Africa theatre · Verified 2026-05-16

This document records verified facts about the loaded geospatial data.
Read before writing any query against `planet_osm_line` or `admin_boundaries`.

---

## OSM Data — `planet_osm_line`

Loaded via `osm2pgsql` using the default Pgsql schema (no custom style file).

### Verified Column Names

```
column_name | data_type
------------+--------------
access      | text
highway     | text          ← road classification
name        | text
oneway      | text          ← 'yes' | '-1' | null (bidirectional)
osm_id      | bigint        ← primary key for routing_graph.id
way         | USER-DEFINED  ← PostGIS geometry (SRID 3857, Web Mercator)
```

> **CRITICAL — SRID:** `way` is in **SRID 3857** (metres, Web Mercator), **not 4326**.

### routing_graph SRID Decision: store in 4326

`routing_graph.geom` is stored as **SRID 4326** (WGS84).
All other SENTINEL spatial data (geofences, threat_events, asset_positions, admin_boundaries)
is in 4326. Storing the routing graph in the same system eliminates transform overhead
at every threat/geofence intersection query at routing time.

**Population query implications:**

```sql
-- Distance cost: ST_Length on SRID 3857 gives metres directly — do NOT transform first
cost              = ST_Length(way) / 1000.0    -- km

-- Store geometry in 4326
geom              = ST_Transform(way, 4326)

-- A* heuristic columns: MUST be geographic degrees (pgr_astar requirement)
-- Transform start/end points from 3857 to 4326 at build time:
x1 = ST_X(ST_Transform(ST_StartPoint(way), 4326))
y1 = ST_Y(ST_Transform(ST_StartPoint(way), 4326))
x2 = ST_X(ST_Transform(ST_EndPoint(way), 4326))
y2 = ST_Y(ST_Transform(ST_EndPoint(way), 4326))
```

### Highway Class Distribution (HOA theatre, verified 2026-05-16)

| highway class | way count | Include in routing_graph? | notes |
|---|---:|---|---|
| residential | 602,455 | ✅ | Urban ops essential |
| track | 292,620 | ✅ | Tactical off-road movement |
| path | 234,423 | ✅ penalised | Foot/light vehicle only |
| unclassified | 225,138 | ✅ | Rural connectors |
| service | 65,311 | ✅ | Logistics access |
| tertiary | 24,370 | ✅ | |
| footway | 11,578 | ❌ | Foot only |
| secondary | 10,634 | ✅ | |
| primary | 7,544 | ✅ | |
| trunk | 6,540 | ✅ | |
| construction | 2,041 | ❌ | Impassable |
| trunk_link | 902 | ✅ | On/off ramps |
| living_street | 896 | ✅ | |
| primary_link | 865 | ✅ | |
| secondary_link | 600 | ✅ | |
| steps | 408 | ❌ | |
| pedestrian | 406 | ❌ | |
| tertiary_link | 387 | ✅ | |
| road | 376 | ✅ | Unclassified |
| motorway | 199 | ✅ | |

**Total included ways (estimated):** ~1.28M edges before topology split.
**Total excluded:** footway, construction, steps, pedestrian.

### Road Class Multipliers for A* Cost Model

Pre-computed at graph build time, stored in `routing_graph.road_class_multiplier`:

```sql
CASE highway
  WHEN 'motorway'        THEN 0.7    -- fast, wide
  WHEN 'trunk'           THEN 0.75
  WHEN 'primary'         THEN 0.8
  WHEN 'secondary'       THEN 0.9
  WHEN 'tertiary'        THEN 1.0    -- baseline
  WHEN 'unclassified'    THEN 1.1
  WHEN 'residential'     THEN 1.2
  WHEN 'service'         THEN 1.4
  WHEN 'living_street'   THEN 1.5
  WHEN 'road'            THEN 1.3
  WHEN 'track'           THEN 1.8    -- rough, slow
  WHEN 'path'            THEN 3.0    -- vehicle penalty
  ELSE                        1.5
END
```

### Oneway handling

| oneway value | cost | reverse_cost | meaning |
|---|---|---|---|
| `NULL` | distance | distance | bidirectional |
| `'yes'` | distance | **-1** | forward only |
| `'-1'` | **-1** | distance | reverse-only (road digitised backwards in OSM) |

> **'-1' edge case:** Do NOT set both cost and reverse_cost to -1.
> That makes the edge impassable in both directions, which is wrong.
> `oneway='-1'` means the road IS traversable — in the direction opposite to digitisation.

```sql
-- Correct oneway SQL in population query:
cost = CASE WHEN oneway = '-1' THEN -1 ELSE ST_Length(way)/1000.0 END,
reverse_cost = CASE WHEN oneway = 'yes' THEN -1 ELSE ST_Length(way)/1000.0 END
```

---

## Access Column Distribution (HOA driveable ways, verified 2026-05-16)

| access | ways | routing_graph treatment | multiplier |
|---|---:|---|---|
| `private` | 2,341 | Include, penalised | 2.5 |
| `yes` | 1,438 | Include, neutral | 1.0 |
| `permissive` | 931 | Include, slight penalty | 1.2 |
| `no` | 429 | **EXCLUDE** — cost=-1, reverse=-1 | — |
| `agricultural` | 293 | Include, penalised | 2.0 |
| `unknown` | 150 | Include, treat as permissive | 1.5 |
| `destination` | 149 | Include, penalised | 1.8 |
| `permit` | 100 | Include, **preferred** (military permit road) | **0.7** |
| `customers` | 59 | Include, penalised | 2.0 |
| `designated` | 11 | Include, slight preference | 0.8 |
| `restricted` | 9 | Include, strongly avoided | 3.0 |
| `delivery` | 4 | Include, penalised | 2.5 |
| `NULL` | majority | Include, neutral | 1.0 |

**Key decisions:**
- `access = 'no'` → excluded from graph entirely (cost = reverse_cost = -1).
- `access = 'permit'` → **preferred** (0.7×). Military assets are authorised on permit roads;
  hostile/civilian traffic cannot use them freely. SENTINEL routing should prefer them.
- `access = 'private'` → avoid but don't block (may be the only route in some areas).

**Cost model: multiplicative chain**
```
final_cost = base_distance_km × road_class_multiplier × terrain_multiplier × access_multiplier × threat_multiplier
```
Add `access_cost_multiplier float DEFAULT 1.0` to `routing_graph` in migration `000031`.

---

## Admin Boundaries — `admin_boundaries`

| column | type | notes |
|---|---|---|
| id | integer | PK |
| boundary | geometry | SRID 4326 — polygon |
| admin_level | integer | 0 = country, 1 = region/state, 2 = district |
| name | text | |
| country_code | text | ISO 3166-1 alpha-2 |

> Data not yet loaded — `SELECT COUNT(*) FROM admin_boundaries` returns 0.
> `make load-gadm` required before reverse geocoding returns non-null values.
> Planned for Phase 4.

---

## 2D Routing Infrastructure — Pre-requisites

### What must happen before `routes/routes.py` is written

```
1. Custom Postgres Dockerfile — infra/docker/postgres/Dockerfile
   FROM postgis/postgis:16-3.4
   RUN apt-get update && apt-get install -y --no-install-recommends postgresql-16-pgrouting \
       && rm -rf /var/lib/apt/lists/*

2. docker-compose.yml — postgres service:
   build:
     context: ./infra/docker/postgres
     dockerfile: Dockerfile
   (remove: image: postgis/postgis:16-3.4)

3. docker compose build postgres && docker compose up -d postgres

4. CREATE EXTENSION IF NOT EXISTS pgrouting; (migration 000031 preamble)

5. Migration 000031 — routing_graph table:
   id bigint, source int, target int,
   cost float, reverse_cost float,
   geom geometry(LineString, 4326),
   road_class text,
   terrain_cost_multiplier float DEFAULT 1.0,
   road_class_multiplier float DEFAULT 1.0,
   x1 float, y1 float, x2 float, y2 float
   + routing_graph_bbox_idx on geom (GiST)

6. make build-routing — populates routing_graph from planet_osm_line,
   runs pgr_createTopology, computes multipliers and A* heuristic columns

7. Verify:
   SELECT COUNT(*) FROM routing_graph WHERE source IS NOT NULL;
   SELECT COUNT(*) FROM routing_graph_vertices_pgr;
   → both must be non-zero before routes.py is written
```

### pgRouting Algorithm: A* (not Dijkstra)

`pgr_astar` requires x1, y1, x2, y2 columns pre-computed on routing_graph.
Reason: HOA graph has ~1.28M edges. Dijkstra explores outward from source
and will time out on long routes. A* heuristic (straight-line to destination)
reduces search space by 60–80% on sparse road graphs.

```sql
-- Verify A* heuristic columns present and populated after build-routing:
SELECT COUNT(*) FROM routing_graph WHERE x1 IS NULL OR x2 IS NULL;
-- Must return 0.
```

### Threat penalty in cost expression

Applied at query time (not stored) via lateral subquery on `threat_events`.
Multiplier: `8.0` — routes strongly avoid threat zones but can pass through
if no alternative exists. Commander can accept the high-cost route.

Pre-filter routing_graph to bbox around from/to corridor before passing
to pgr_astar to limit per-edge subquery load:
```sql
WHERE rg.geom && ST_Expand(
    ST_Envelope(ST_Collect(from_pt, to_pt)),
    2.0  -- 2 degree buffer
)
```

---

## 2D Docker Image Resolution (verified 2026-05-16)

### The problem
`postgis/postgis:16-3.4` does not include pgRouting.
`pgrouting/pgrouting:16-3.8` does not exist on Docker Hub.
Custom Dockerfile + apt was attempted but apt sources timed out in the running container.

### The solution
**`pgrouting/pgrouting:16-3.5-4.0`** — confirmed pullable, 215 MB, linux/amd64.

Tag format: `{pg_major}-{postgis_major.minor}-{pgrouting_major.minor}`

| Component | Version |
|---|---|
| PostgreSQL | 16 |
| PostGIS | 3.5 |
| pgRouting | 4.0.1 |

This is a **drop-in replacement** for `postgis/postgis:16-3.4` in `docker-compose.yml`.
No custom Dockerfile required. All volumes, ports, environment variables unchanged.

**Already applied in `docker-compose.yml`:**
```yaml
postgres:
  image: pgrouting/pgrouting:16-3.5-4.0
```

### Phase 0 infrastructure steps (revised — no Dockerfile needed)

```bash
# 1. Pull image (already done during verification)
docker pull pgrouting/pgrouting:16-3.5-4.0

# 2. docker-compose.yml already updated — rebuild container
docker compose stop postgres
docker compose rm -f postgres
docker compose up -d postgres

# 3. Wait for postgres to be ready
docker exec sentinel-postgres pg_isready -U sentinel_migration

# 4. Verify both extensions available
docker exec -i sentinel-postgres psql -U sentinel_migration -d sentinel -c "
  SELECT name, default_version FROM pg_available_extensions
  WHERE name IN ('postgis','pgrouting')
  ORDER BY name;
"

# 5. Apply migration 000031 (creates routing_graph + CREATE EXTENSION pgrouting)
# 6. make build-routing
# 7. Verify: SELECT COUNT(*) FROM routing_graph WHERE source IS NOT NULL;
```

### pgRouting 4.0 API note
pgRouting 4.0 deprecated some 3.x functions. Use `pgr_astar()` (stable since 3.2).
Avoid `pgr_createTopology` if it shows deprecation warnings — use `pgr_extractVertices`
as the topology-building alternative. Verify at the start of the session:
```sql
SELECT pgr_version();
-- Expect: 4.0.1
```
