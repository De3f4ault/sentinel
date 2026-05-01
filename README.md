# SENTINEL

**A Coalition Geospatial Command & Control Intelligence Platform**

---

## What This Is

SENTINEL is a multi-tenant geospatial C2 platform designed for coalition military operations. It provides a unified operational picture across independent commands — each seeing only its own data, with a Joint Operations Commander seeing everything.

It is not a map viewer. It is a full C2 intelligence system: ingesting real sensor data, reasoning spatially over real terrain, detecting threats from real incident history, and surfacing operationally actionable intelligence in real time.

---

## Quick Start

```bash
# Prerequisites: Docker, golang-migrate, gpsd-clients (for sim)

# 1. Start the full stack
make dev

# 2. Apply migrations (in another terminal)
make migrate-up

# 3. Load seed data (two test tenants: ALPHA, BRAVO)
make seed

# 4. Run the breach scenario demo
make dev-sim
# Watch http://localhost:5173 for a breach alert in ~30 seconds
```

---

## Architecture

See `docs/architecture/` — written before any code was implemented.

| Document | What it covers |
|---|---|
| [failure_model.md](docs/architecture/failure_model.md) | What every component does when it fails |
| [trust_chain.md](docs/architecture/trust_chain.md) | JWT → tenant_id → SET LOCAL → RLS |
| [rls_contract.md](docs/architecture/rls_contract.md) | PgBouncer transaction mode + SET LOCAL rule |
| [audit_chain.md](docs/architecture/audit_chain.md) | Hash-chained tamper-evident audit log |
| [notify_pattern.md](docs/architecture/notify_pattern.md) | NOTIFY as wake-up signal, not data carrier |

---

## The Stack

```
C
  GPS/NMEA ingestion daemon     c/gps_daemon/
  Geofence breach engine (.so)  c/geofence_engine/

Python
  FastAPI API + WebSocket       api/
  Procrastinate workers         workers/

PostgreSQL / PostGIS / pgRouting
  Schema + migrations           schema/migrations/
  All spatial intelligence      (ST_Within, ST_Buffer, pgr_dijkstra)
  RLS tenant isolation          (enforced at engine level)
  LISTEN/NOTIFY event bus       (wake-up only — data in tables)

JavaScript
  Mapbox GL JS + deck.gl        frontend/
```

---

## The Most Important Test

```bash
make test-rls
```

Tests that one tenant cannot see another tenant's data. Runs in CI on every push. Failure blocks merge. There is no override.

---

## Build Sequence

| Phase | What ships | Status |
|---|---|---|
| 1 | Schema + RLS + tenant model + static map | Foundation |
| 2 | Live asset tracking (simulated NMEA) | Tracking |
| 3 | C GPS daemon via libpq | Polyglot boundary |
| 4 | C geofence engine + NOTIFY breach alerts | Core C2 |
| 5 | pgRouting terrain-aware route planning | Intelligence |
| 6 | ACLED/GTD threat layer + nightly heatmap | Threat layer |
| 7 | Line-of-sight + change detection | Deep intelligence |
| 8 | After-action review temporal replay | Operational learning |
| 9 | Security hardening + JOC cross-tenant view | Production ready |

Each phase ships a working, demonstrable system. There is no phase where SENTINEL is broken — only phases where it is less complete.

---

## Data Sources

| Dataset | Source | Role |
|---|---|---|
| Road network | OSM / Geofabrik | pgRouting graph |
| Elevation | SRTM 30m + Copernicus 10m | Route cost, line-of-sight |
| Conflict events | ACLED | Threat layer seeding |
| Terrorism data | Global Terrorism Database | Threat augmentation |
| Crisis assessments | UNOSAT / UNITAR | Infrastructure damage |
| Admin boundaries | GADM | Theatre definitions |
| Base cartography | Natural Earth | Map base layer |
| Live aircraft | OpenSky Network ADS-B | Air asset tracking |
| Satellite imagery | Sentinel-2 / ESA | Change detection |
| Aerial imagery | OpenAerialMap | Tactical detail |

No proprietary data. No licensed feeds. Theatre-agnostic — swap the regional extract.

---

## Licence

MIT
