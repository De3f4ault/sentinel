# Phase 4 — ACLED/GTD Threat Intelligence Layer
# Architecture Decision Record
# Last updated: 2026-05-18

---

## What real systems do — and what we currently have

Real threat intelligence pipelines in use by humanitarian orgs (OCHA), security
companies (Control Risks, G4S), and open-source C2 implementations share three
common tiers:

1. **Ingest tier** — scheduled ETL from authoritative conflict databases (ACLED,
   UCDP-GED, GTD). Idempotent upserts, not appends. ACLED is a "living" dataset:
   events are revised retrospectively. A simple `INSERT` will drift from truth
   within one weekly update cycle.

2. **Derived products tier** — post-ingest computation produces two consumable
   artefacts: a grid-based density heatmap (KDE approximation) and proximity
   alerts (conflict events within defined radii of tracked assets). Both are
   written back to the database as materialised results so API queries remain O(1).

3. **Delivery tier** — REST endpoint serves GeoJSON of current threat events;
   WebSocket broadcasts proximity alert events when new high-severity events
   land within range of a tenant's assets.

### What our schema already has (correctly)

- `threat_events` (000012) — ACLED fields mapped correctly: `source_id` = ACLED
  `event_id_cnty`, `fatalities`, `actors`, `sub_event_type`, `admin1/2`,
  `danger_buffer` (ST_Buffer of location, radius in metres), `expires_at`
- `threat_import_batches` (000013) — batch provenance with `affected_bbox` for
  incremental queries
- `threat_heatmaps` (000017) — PostGIS raster table for nightly KDE output
- `threat_source` enum: `acled | gtd | unosat | manual`
- `threat_severity` enum: `low | medium | high | critical`

### What is missing

1. **`acled_import.py` worker** — does not exist. Stubs in `app.py` only.
2. **`heatmap_builder.py` worker** — does not exist. The `threat_heatmaps` raster
   table is empty. The schema uses PostGIS `raster` type but there is no ST_KDE
   function — this approach needs to change (see §3 below).
3. **`/api/v1/threats` REST endpoint** — does not exist. The frontend has no way
   to load threat events.
4. **`threat_channel` NOTIFY listener** — `NotifyListenerManager` has no
   `ThreatListenerChannel`. Proximity alerts from new imports cannot be pushed
   to the frontend via WebSocket.
5. **Frontend threat layer** — no heatmap layer, no threat event markers, no
   proximity alert sidebar panel.
6. **ACLED API credentials** — not in `.env`. Requires ACLED account (free
   registration at acleddata.com).

---

## 1. ACLED Ingest Worker — `acled_import.py`

### API Facts (official ACLED documentation)

- Endpoint: `https://api.acleddata.com/acled/read`
- Auth: query params `key=<API_KEY>&email=<REGISTERED_EMAIL>`
- Response: JSON with a `data` array; each element is one conflict event
- Pagination: `&limit=5000&page=N` — increment until response `count < limit`
- Geography filter: `&latitude=X&longitude=Y&radius=Z` OR `&country=Somalia`
  OR `&admin1=Jubbada%20Hoose` (URL-encoded admin names)
- HOA filter: country list → Somalia, Ethiopia, Eritrea, Djibouti, Yemen, Kenya
- Date filter: `&event_date=2024-01-01|2026-12-31&event_date_where=BETWEEN`
  — use `last_import_date` high-water mark for incremental runs
- Key ACLED fields to map:

| ACLED field        | Our column         | Notes                              |
|--------------------|--------------------|------------------------------------|
| `event_id_cnty`    | `source_id`        | Unique per country+year. Use for upsert. |
| `event_date`       | `event_date`       | DATE, not timestamptz — no time of day |
| `event_type`       | `event_type`       | Battles / Explosions / VAC / Protests |
| `sub_event_type`   | `sub_event_type`   | Armed clash, Shelling, Suicide bomb |
| `actor1`, `actor2` | `actors`           | Text array — join both actors      |
| `fatalities`       | `fatalities`       | Primary severity input             |
| `latitude`         | `location`         | ST_MakePoint(longitude, latitude)  |
| `longitude`        | `location`         | —                                  |
| `country`          | `country`          | Direct map                         |
| `admin1`           | `admin1`           | Province                           |
| `admin2`           | `admin2`           | District                           |
| `notes`            | `description`      | Free text event description        |

### Severity mapping (fatalities-first, type-aware)

Real implementations (Control Risks, OSINT analysts) use fatality count as the
primary severity signal with event type as a tiebreaker:

```python
def _severity(event_type: str, fatalities: int) -> str:
    if fatalities >= 10:
        return 'critical'
    if fatalities >= 3:
        return 'high'
    if fatalities >= 1:
        return 'medium'
    # Zero-fatality events: type matters
    if event_type in ('Battles', 'Explosions/Remote violence'):
        return 'medium'   # armed activity even without deaths
    return 'low'
```

### Upsert strategy (not INSERT — ACLED revises historical data)

```sql
INSERT INTO threat_events (
    source, source_id, import_batch_id, source_hash,
    location, severity, event_type, sub_event_type,
    description, fatalities, actors,
    country, admin1, admin2, event_date,
    danger_buffer, buffer_radius_m, expires_at
) VALUES ($1, $2, ...)
ON CONFLICT (source, source_id) DO UPDATE SET
    -- Overwrite mutable fields; ACLED revises fatalities/descriptions
    severity        = EXCLUDED.severity,
    fatalities      = EXCLUDED.fatalities,
    description     = EXCLUDED.description,
    actors          = EXCLUDED.actors,
    sub_event_type  = EXCLUDED.sub_event_type,
    danger_buffer   = EXCLUDED.danger_buffer,
    import_batch_id = EXCLUDED.import_batch_id,
    source_hash     = EXCLUDED.source_hash;
-- source_id is UNIQUE(source, source_id) — this is the dedup key
```

### Danger buffer

Each event gets a `danger_buffer` polygon:
```sql
danger_buffer = ST_Buffer(
    location::geography,
    buffer_radius_m
)::geometry
```
Default `buffer_radius_m` by event type:
- `Battles` → 2000m (2km effective combat radius)
- `Explosions/Remote violence` → 1000m (blast/shrapnel radius)
- `Violence against civilians` → 500m
- `Protests`, `Riots` → 200m

### Schedule

Weekly upsert (ACLED releases on Fridays) + daily incremental for the most
recent 30 days (events added/revised mid-week). Cron: `0 6 * * 1` (weekly,
Monday 06:00) + `0 6 * * *` (daily, incremental last 30 days).

### expires_at — threat decay

Events do not remain relevant forever. Real systems apply temporal decay:
```python
DECAY_DAYS = {
    'Battles':                          90,
    'Explosions/Remote violence':       60,
    'Violence against civilians':       30,
    'Protests':                         14,
    'Riots':                            14,
    'Strategic developments':           180,
}
expires_at = event_date + timedelta(days=DECAY_DAYS.get(event_type, 60))
```

---

## 2. Heatmap Builder — `heatmap_builder.py`

### Why the PostGIS raster approach needs changing

The current `threat_heatmaps` schema stores a PostGIS `raster`. There is no
`ST_KDE` function in PostGIS. The correct production approach at our scale
(HOA: ~50km² grid cells, ~10,000 events/year) is:

**Grid-based density aggregation** — standard in production GIS pipelines:

```sql
-- Generate a 0.25° grid over HOA, count events within each cell
-- weighted by (fatalities + 1) to give severity mass, not just count.
WITH grid AS (
    SELECT ST_MakeEnvelope(
        g.x, g.y, g.x + 0.25, g.y + 0.25, 4326
    ) AS cell,
    g.x AS lon_centre,
    g.y AS lat_centre
    FROM generate_series(33.0, 65.0, 0.25) g(x),
         generate_series(-12.0, 20.0, 0.25) g2(y)  -- HOA bounds
),
weighted AS (
    SELECT
        grid.lon_centre,
        grid.lat_centre,
        grid.cell,
        COUNT(te.id)                        AS event_count,
        COALESCE(SUM(te.fatalities + 1), 0) AS weighted_mass,
        MAX(te.severity::text)              AS max_severity
    FROM grid
    LEFT JOIN threat_events te ON (
        ST_Within(te.location, grid.cell)
        AND te.expires_at > now()          -- only non-decayed events
    )
    GROUP BY grid.lon_centre, grid.lat_centre, grid.cell
    HAVING COUNT(te.id) > 0               -- skip empty cells
)
SELECT * FROM weighted;
```

This produces a GeoJSON FeatureCollection of grid cells with `event_count`
and `weighted_mass` properties — exactly what MapLibre's `heatmap-weight`
expression consumes.

### Schema change required

The `raster` column in `threat_heatmaps` is unnecessary. Instead, materialise
the grid result as JSONB:

```sql
-- Migration 000033 — replace raster with grid JSONB
ALTER TABLE threat_heatmaps
    DROP COLUMN rast,
    ADD COLUMN grid_geojson jsonb NOT NULL DEFAULT '{}',
    ADD COLUMN cell_size_deg double precision NOT NULL DEFAULT 0.25,
    ADD COLUMN event_count integer NOT NULL DEFAULT 0,
    ADD COLUMN bbox geometry(Polygon, 4326);
```

This eliminates the PostGIS raster extension requirement and makes the heatmap
endpoint a trivial `SELECT grid_geojson FROM threat_heatmaps WHERE is_current`.

### Schedule

Nightly at 02:00 UTC: `0 2 * * *`. Recalculates after the previous day's
ACLED incremental import. Marks old heatmap rows as `is_current = false`
before writing the new one.

---

## 3. Proximity Alert — `threat_channel` NOTIFY

When `acled_import.py` completes a batch, it fires a PostgreSQL `NOTIFY` on
`threat_channel` for every threat event whose `danger_buffer` overlaps with
any active asset's last known position:

```sql
-- After batch upsert, find overlapping assets
SELECT DISTINCT a.id, a.tenant_id, a.name, te.id AS threat_id
FROM threat_events te
JOIN asset_positions ap ON ST_Intersects(te.danger_buffer, ap.position::geometry)
JOIN assets a ON a.id = ap.asset_id
WHERE te.import_batch_id = $1
  AND ap.superseded_by IS NULL
  AND ap.received_at > now() - interval '4 hours'; -- only recent positions
```

This drives a new `ThreatListenerChannel` in `listener.py` that broadcasts:
```json
{
  "type":        "threat_proximity",
  "asset_id":    "...",
  "threat_id":   "...",
  "event_type":  "Explosions/Remote violence",
  "severity":    "high",
  "fatalities":  4,
  "distance_m":  850,
  "description": "Shelling reported near Mogadishu port..."
}
```

This is the real operational value: an asset moves into a danger buffer, or a
new threat event is imported that overlaps a current asset position — the JOC
sees an alert immediately.

---

## 4. REST API — `/api/v1/threats`

```
GET /threats?bbox=33,-12,65,20&severity=high,critical&since=2024-01-01
→ GeoJSON FeatureCollection of threat_events within bbox

GET /threats/heatmap
→ current grid_geojson from threat_heatmaps WHERE is_current

GET /threats/{id}
→ single threat event detail

GET /threats/proximity?asset_id={uuid}&radius_m=5000
→ threat events whose danger_buffer intersects a 5km circle around asset
```

---

## 5. Frontend Threat Layer

Three MapLibre layers added in sequence (below asset markers):

**Layer 1: Heatmap density** (loaded from `/threats/heatmap`)
```js
map.addLayer({
  id: 'threat-heat',
  type: 'heatmap',
  source: 'threats-heat-source',
  paint: {
    'heatmap-weight':     ['interpolate', ['linear'], ['get', 'weighted_mass'], 0, 0, 100, 1],
    'heatmap-intensity':  ['interpolate', ['linear'], ['zoom'], 0, 1, 10, 3],
    'heatmap-color': [
      'interpolate', ['linear'], ['heatmap-density'],
      0,   'rgba(0,0,0,0)',
      0.2, 'rgba(255,235,0,0.4)',
      0.5, 'rgba(255,140,0,0.6)',
      0.8, 'rgba(200,0,0,0.75)',
      1.0, 'rgba(139,0,0,0.9)',
    ],
    'heatmap-radius': ['interpolate', ['linear'], ['zoom'], 0, 20, 10, 40],
    'heatmap-opacity': 0.75,
  }
})
```

**Layer 2: Threat event markers** (loaded from `/threats?severity=high,critical`)
- Red `!` circles for `critical`, orange for `high`
- Click → popup with event type, date, fatalities, actors, description
- MapLibre `symbol` layer with `icon-image` driven by `severity`

**Layer 3: Danger buffer zones** (optional overlay)
- Semi-transparent fill polygons from `danger_buffer` field
- Red fill for `critical`, orange for `high` — toggled by layer control

**WebSocket**: `threat_proximity` message type drives a new sidebar panel
"Threat Alerts" — same pattern as breach alerts.

---

## 6. Credentials Required

| Var | Source | Notes |
|-----|--------|-------|
| `ACLED_API_KEY` | acleddata.com free registration | Required for `/acled/read` API |
| `ACLED_EMAIL` | Same account email | Passed as query param alongside key |
| `GTD_DATA_PATH` | Local path | GTD is download-only (no API). CSV imported from local file. |

GTD (Global Terrorism Database) has no live API — it is released annually as a
CSV download by the National Consortium for the Study of Terrorism (START) at
University of Maryland. The `gtd_import.py` task reads from a mounted volume
path. Register at start.umd.edu/gtd to obtain the dataset.

---

## 7. Implementation Order

```
1. Migration 000033 — alter threat_heatmaps (drop raster, add grid_geojson)
2. acled_import.py  — ACLED API client, upsert, batch provenance, NOTIFY
3. heatmap_builder.py — grid KDE query, write to threat_heatmaps
4. listener.py      — ThreatListenerChannel (threat_channel NOTIFY)
5. /threats routes  — GeoJSON endpoint, heatmap endpoint, proximity endpoint
6. Frontend         — heatmap layer, threat markers, proximity alert panel
7. gtd_import.py    — CSV ingest from mounted volume path (lower priority)
```

Steps 1–3 are pure backend with no frontend dependency.
Steps 4–5 can be built and tested before the frontend exists (curl/psql).
Step 6 is the full integration visible in the JOC.
