# SENTINEL — NOTIFY Pattern

> PostgreSQL LISTEN/NOTIFY is a wake-up mechanism, not a message bus.
> SENTINEL uses it exclusively as a signal. Data always comes from the table.

---

## The Problem with NOTIFY as a Data Carrier

A naive breach alert pipeline:

```
C engine detects breach
    → pg_notify('breach_channel', '{"asset":"abc","zone":"xyz"}')
        → Python listener receives payload
            → WebSocket pushes alert to commander
```

This fails silently under a specific condition: if no listener is connected when `pg_notify` fires, the notification is discarded. PostgreSQL does not buffer notifications for absent listeners. The Python process restarted a moment before the breach — the breach alert is gone.

For a geofence breach in a C2 system, a silently dropped alert is not an edge case. It is the scenario that matters most.

---

## The Correct Pattern: Event Sourcing

```
C engine detects breach
    → INSERT INTO breach_events (...) VALUES (...)   ← durable write
        → AFTER INSERT trigger: pg_notify('breach_channel', '')  ← empty payload
            → Python listener wakes up
                → SELECT * FROM breach_events WHERE acknowledged = false
                    → WebSocket pushes alert to commander
                        → UPDATE breach_events SET acknowledged = true WHERE id = $1
```

The NOTIFY carries no data. Its only function is to wake the listener. The listener reads from the table. The table is durable.

---

## On Reconnect

When the NOTIFY listener reconnects after any disconnection:

```python
async def on_reconnect():
    # Don't wait for the next NOTIFY.
    # Read everything that happened while we were down.
    events = await conn.fetch(
        "SELECT * FROM breach_events WHERE acknowledged = false ORDER BY detected_at"
    )
    for event in events:
        await push_to_websocket(event)
        await acknowledge(event["id"])
```

Events that occurred during the outage are delivered, in order, on reconnect. No breach is lost. The delay is bounded by reconnection time, not by the notification mechanism.

---

## Channels Used in SENTINEL

| Channel | Trigger | Consumer | Payload |
|---|---|---|---|
| `breach_channel` | INSERT on `breach_events` | `ws/listener.py` | Empty — always |
| `route_invalidated` | Procrastinate task completion after threat batch import | `ws/listener.py` | Empty |
| `asset_update` | INSERT on `asset_positions` (sampled — not every position) | `ws/listener.py` | Empty |

All payloads are empty. This is policy, not convention.

---

## What SENTINEL Does Not Use NOTIFY For

- Passing data between services — data moves through PostgreSQL tables
- Replacing a message broker — Procrastinate handles task queuing natively
- Streaming position data — positions are pushed via WebSocket from a polling query, not from per-insert NOTIFY (volume would be too high for NOTIFY at tracking rates)
