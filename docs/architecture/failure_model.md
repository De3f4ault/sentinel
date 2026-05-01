# SENTINEL — Failure Model

> Written before any implementation code.
> Every failure mode below represents a deliberate design decision, not a gap.
> A system with an undefined failure mode is not a reliable system — it is an
> optimistic one.

---

## Principle

For every component, define:
1. What the failure looks like
2. What the system does in response
3. What the operator sees
4. When normal operation resumes

"The system crashes" is not a failure mode. It is an absence of one.

---

## Component Failure Modes

### GPS Ingestion Daemon

| Failure | Response | Operator View | Recovery |
|---|---|---|---|
| PostgreSQL unreachable | `ring_buffer.c` buffers positions locally in memory | Asset positions freeze on map; staleness indicator appears after 30s | Daemon flushes buffer to DB on reconnect; positions replay in order |
| Daemon process crash | Last known position retained in DB with stale timestamp | Staleness indicator after 30s; no movement updates | Daemon restarts (supervised by systemd/Docker); reconnects to gpsd replay or hardware |
| NMEA source disconnects | Daemon detects EOF or socket close; logs event; waits for reconnect | Same as crash — staleness indicator | Source reconnects; daemon resumes parsing |
| Malformed NMEA sentence | Sentence is discarded; error counter incremented; logged | No visible effect on map; error rate visible in health endpoint | Parser continues on next sentence; no state corruption |
| libpq connection pool exhausted | Write blocks until connection available; ring buffer absorbs backpressure | Positions may lag by ring buffer depth | Pool pressure resolves; buffered positions flush |

**Ring buffer design constraints:**
- Capacity: 10,000 position records (configurable at compile time)
- Overflow policy: oldest records overwritten (ring semantics — recency preserved)
- Persistence: in-process memory only — daemon crash loses the buffer
- Rationale: A daemon crash under DB outage loses buffered positions. This is accepted. The alternative (mmap persistence) adds complexity; for the threat model, brief position gaps during dual-failure scenarios are tolerable.

---

### PostgreSQL / PostGIS

| Failure | Response | Operator View | Recovery |
|---|---|---|---|
| Database unreachable | API returns 503 on all endpoints; WebSocket sends `{"type":"database_unavailable"}` event | Map freezes; alert banner appears; commanders know they have lost the picture | API reconnects on database recovery; commanders receive `{"type":"database_restored"}` |
| Replica lag (if applicable) | All reads route to primary in Phase 1; replica lag is not a failure mode until Phase 9 | — | — |
| Disk full | PostgreSQL stops accepting writes; INSERT fails | Same as unreachable from application perspective | Operator intervention required; position data in daemon ring buffer |
| RLS policy error | Query returns zero rows (restrictive default) — never returns wrong rows | Commander sees empty data, not another tenant's data | Correct failure direction — security boundary holds |

**Failure direction of RLS:** A misconfigured RLS policy causes data to be hidden, not exposed. The security boundary fails closed. This is by design.

---

### Python API / FastAPI

| Failure | Response | Operator View | Recovery |
|---|---|---|---|
| Process crash | WebSocket connections drop; clients attempt reconnect | Browser shows disconnected state; reconnect logic fires | Process restarts; clients reconnect; sequence-number protocol requests missed events |
| WebSocket connection drops | Client-side reconnect with exponential backoff (max 30s) | Brief disconnection indicator | On reconnect, client sends `last_seq` to API; API replays missed events from `breach_events` table |
| NOTIFY listener dies | Listener reconnects to PostgreSQL; on reconnect reads all `breach_events WHERE acknowledged = false` | No visible effect if reconnection is fast; staleness indicator if slow | Listener reads backlog; missed breach events are delivered — none are lost |
| Slow route planning request | pgRouting query timeout at 30s; API returns 408 | Route planning spinner times out; error displayed | Commander retries; if persistent, indicates routing graph issue |

**WebSocket sequence number contract:**
Every WebSocket message carries a monotonically increasing `seq` integer. On reconnect, client sends `{"type":"reconnect","last_seq":N}`. API queries `breach_events WHERE seq > N AND tenant_id = $1`. Missed events are replayed. If `last_seq` is unknown (fresh connection), all unacknowledged events are sent.

---

### Procrastinate Workers

| Task | Failure Response | Retry Profile | Alert |
|---|---|---|---|
| Nightly heatmap | Task fails; last heatmap remains visible | 3 retries, 1h apart | Health endpoint flags stale heatmap age |
| ACLED import | Task fails; existing threat data unchanged | 3 retries, 15m apart | Health endpoint flags import failure |
| AAR reconstruction | Task fails; replay unavailable for that operation | 3 retries, 5m apart | UI shows "Replay unavailable — retry queued" |
| OpenSky poll | Task fails; last known ADS-B positions retained | 5 retries, 30s apart | ADS-B positions show staleness indicator after 2 missed polls |
| Change mask ingest | Task fails; existing change overlay unchanged | 3 retries, 1h apart | Health endpoint flags stale imagery age |

**Worker crash:** Procrastinate tasks survive worker process crash — task state is in PostgreSQL. On worker restart, pending tasks resume. No task is lost.

---

### PgBouncer

| Failure | Response | Operator View | Recovery |
|---|---|---|---|
| PgBouncer process crash | API loses database connectivity; returns 503 | Same as PostgreSQL unreachable | PgBouncer restarts; API reconnects |
| Pool exhausted | New requests queue or timeout | Slow API responses; eventual 503 | Load pressure must reduce; consider pool size increase |

**PgBouncer must run in transaction pooling mode.** Session pooling mode is incompatible with `SET LOCAL` tenant isolation. See `rls_contract.md`.

---

### Frontend / WebSocket Client

| Failure | Response | Operator View | Recovery |
|---|---|---|---|
| WebSocket disconnects | Exponential backoff reconnect; sequence-number catch-up | Disconnection indicator; stale data banner | Reconnects; catches up on missed events |
| Mapbox GL JS tile load failure | Tiles render blank or fall back to cached version | Partial map tiles missing | Browser retries automatically |
| Browser tab crash | All state lost | User reopens; full state reloaded from API on init | — |

---

## Dual Failure Scenarios

These are the scenarios that expose naive designs:

### GPS Daemon + PostgreSQL Both Down

- Daemon is buffering in `ring_buffer.c`
- API is returning 503
- Commanders see frozen map with staleness indicator and database unavailable banner
- **Recovery sequence:** PostgreSQL recovers first → API recovers → daemon flushes ring buffer → positions replay → map updates. No positions lost up to ring buffer capacity.

### NOTIFY Listener Down During Breach

- Asset crosses geofence boundary
- C engine detects breach; writes to `breach_events` table
- NOTIFY fires; no listener is connected; notification discarded
- **Recovery:** Listener reconnects; reads `breach_events WHERE acknowledged = false`; delivers breach alert. Alert is delayed by reconnection time, not lost.

### Worker Crash During ACLED Import

- Procrastinate task is mid-import; worker dies
- Task state in PostgreSQL: `status = 'doing'`
- On worker restart: Procrastinate detects stale task; re-queues it
- Import worker is idempotent — re-running on partially-imported batch is safe (upsert on `threat_events` by `source_id`)

---

## Staleness Indicators

The frontend must display staleness clearly. Commanders must know when they have lost the picture — not discover it by noticing that nothing has moved.

| Signal | Trigger | Display |
|---|---|---|
| Asset position stale | No position update in > 30s | Orange ring around asset icon; tooltip shows last-update time |
| Database unavailable | WebSocket `database_unavailable` event | Red banner: "Operational picture unavailable — database connection lost" |
| ADS-B stale | > 2 missed OpenSky polls | ADS-B icons greyed; tooltip shows last ADS-B update time |
| Heatmap stale | Heatmap age > 25h | Heatmap opacity reduced; tooltip shows generation timestamp |

**Design principle:** When in doubt, show less, not wrong. A greyed-out icon is operationally safer than a confidently displayed stale position.

---

## What We Have Chosen Not To Handle

These are deliberate scope exclusions, not gaps:

| Scenario | Decision | Rationale |
|---|---|---|
| PostgreSQL primary failure with replica promotion | Not handled in Phase 1-6 | Adds operational complexity; Phase 1 is single-node |
| Daemon ring buffer persistence across crashes | Not implemented | mmap persistence adds complexity; dual-failure (daemon crash + DB outage) position gaps are tolerable |
| Multi-region / geo-distributed deployment | Not in scope | Single theatre, single PostgreSQL node |
| Hardware GPS failure | Out of scope — hardware problem | Daemon receives EOF from gpsd; treats as source disconnect |

Acknowledging what the system does not handle is architecture. Pretending it handles everything is not.
