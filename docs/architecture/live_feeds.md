# SENTINEL C2 — Live Feed Architecture

Phase 3 decisions, rationale, and operational constraints for the three live
data ingest pipelines.

---

## 1. AISHub → aisstream.io

**Decision:** The original design specified AISHub as the AIS data source.
aisstream.io was chosen instead.

**Rationale:** AISHub requires a station contribution (running your own VHF
receiver) or a paid commercial API contract. aisstream.io provides a free
developer tier with a persistent WebSocket API, pre-decoded JSON (no NMEA
parsing required), and geographic bounding-box filtering built into the
subscription message — eliminating the need to filter HOA coverage client-side.
The HOA bounding box (`[[-12.0, 33.0], [20.0, 65.0]]`) covers the Gulf of Aden,
Somali coastal waters, and Red Sea with high vessel density during live
operations.

**Coverage note:** The free tier at aisstream.io is rate-limited per account but
not geographically restricted. The Gulf of Aden and Somali coast are among the
highest-traffic AIS lanes globally; the free tier is sufficient for development
and low-tempo exercise use. For sustained 24/7 HOA theatre monitoring, evaluate
whether the free tier's message volume cap is sufficient or upgrade to a paid
plan. API key stored in `AISSTREAM_API_KEY` env var.

**Known limitations (observed 2026-05-18, beta service):**

- `stream.aisstream.io` rejects the default TLS SNI handshake from the
  `websockets` Python library. Fixed by passing a custom `ssl.SSLContext` with
  `check_hostname=False`, `verify_mode=CERT_NONE` to `websockets.connect()`.
  Auth is in the JSON payload, not TLS, so CERT_NONE is acceptable here.
- The stream endpoint throttles per API key when the same key opens multiple
  connections in rapid succession (< 60s apart). The Procrastinate periodic task
  connects once per minute — within the safe window. Avoid manual testing loops
  that hammer the endpoint; allow 60+ seconds between test runs.
- aisstream.io is in **beta** and provides no SLA. Silent TCP drops without a
  WebSocket close frame are normal under load. The task's `try/except` around
  `websockets.connect()` logs the error and returns gracefully; the next cron
  invocation will retry automatically.

---

## 2. OpenSky Anonymous → OAuth2

**Decision:** The original design used OpenSky's anonymous (unauthenticated)
REST endpoint. OAuth2 client credentials are used instead.

**Rationale:** The anonymous tier allows approximately 400 API credits per day,
which at one request per minute equates to roughly 6.7 hours of operation before
exhaustion — insufficient for a 24-hour watch cycle. An authenticated free
account provides 4,000 credits/day (~2.8 days per polling cycle), which covers
a full 24-hour operation with headroom. The token is obtained via the OAuth2
client credentials flow against the OpenSky Keycloak endpoint
(`https://auth.opensky-network.org/auth/realms/opensky-network/protocol/openid-connect/token`).
Note: the older `/api/login` path returns HTTP 403 and is retired. The token
is cached module-level and refreshed automatically 30 seconds before expiry —
the implementation in `opensky.py::_get_access_token()` handles this. Credentials
are stored in `OPENSKY_CLIENT_ID` and `OPENSKY_CLIENT_SECRET` env vars. If
credentials are absent the task silently falls back to anonymous access (with a
warning log).

---

## 3. Deduplication Priority Reversal (gps_daemon > ais)

**Decision:** The dedup priority order is `gps_daemon > ais > adsb > manual >
simulated > sigint`. An earlier draft had `ais > gps_daemon`.

**Rationale:** A direct hardware GPS daemon feed (`gps_daemon`) is sub-metre
accuracy at sub-second latency — it is a ground truth source. AIS broadcasts
at 2–10 second intervals with ±10m typical accuracy and is derived from the
vessel's own GPS receiver plus radio transmission delay. When a vessel has both
a direct GPS daemon connection (e.g. via a SENTINEL ground station) and an AIS
transponder, the GPS daemon position is authoritative and the AIS position
should be marked superseded. The reversal was made when the `asset_source` enum
was confirmed to include `gps_daemon` as a discrete source type separate from
`ais`. The priority table is defined in `position_dedup.py::_SOURCE_PRIORITY`
and is the single source of truth — any future source additions should be added
there with justification.

---

## 4. AIS WebSocket Connection Model

**Decision:** The AIS ingest uses a **reconnecting short-session model** rather
than a true persistent long-running connection.

**Rationale and trade-offs:** Each Procrastinate task invocation opens one
WebSocket connection, streams for `_STREAM_DURATION_SECONDS` (55 seconds by
default), then closes and returns. The next invocation (scheduled every 60
seconds via `*/1 * * * *` cron) opens a fresh connection. This produces a ~5
second gap between sessions. This was chosen deliberately: Procrastinate tasks
are not designed as infinite loops; a true long-running WebSocket daemon should
be implemented as a separate process (e.g. a dedicated asyncio service) outside
the task queue. The 55s/60s model is appropriate for development and exercise
use. If real-time maritime tracking with no position gaps is required, implement
`tasks/ais_daemon.py` as a standalone persistent service and remove the periodic
task. Document this decision here when that transition is made.

---

## 5. Heading Arrow Speed Threshold

**Decision:** The heading arrow on the map is hidden when `speed_knots <= 0.5`.
A single threshold is applied to all asset types.

**Rationale:** The 0.5-knot threshold was chosen as a practical compromise.
Aircraft below 0.5 kn are stationary (parked or taxiing on the spot) and a
heading arrow pointing in an arbitrary direction based on the last GPS fix would
mislead the operator. For vessels, 0.5 kn is below typical anchor-drift speeds
(0.1–0.3 kn), so vessels at anchor will show a heading arrow, which is
acceptable — at anchor the bow direction is meaningful (points into current).
A type-aware threshold (`0.5 kn` for aircraft, `2.0 kn` for vessels) was
considered but not implemented; the single threshold was judged sufficient for
Phase 3 scope. Revisit if anchored vessels cause operator confusion in
exercises. Implementation is in `frontend/src/map/assets.js`.
