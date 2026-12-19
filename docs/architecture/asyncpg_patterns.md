# asyncpg Patterns — Sentinel C2

> Canonical reference for asyncpg query patterns used across all route handlers.
> **Read this before writing any new database query.**
> Last updated: Phase 2C

---

## Pattern 1 — UUID parameters

asyncpg does not accept UUID strings as `$N` parameters directly when the column is `uuid` type.
Always cast in SQL, never pre-parse in Python.

```python
# CORRECT
row = await conn.fetchrow(
    "SELECT * FROM assets WHERE id = $1::uuid",
    asset_id_string,   # plain str
)

# WRONG — will raise asyncpg.exceptions.DataError
row = await conn.fetchrow(
    "SELECT * FROM assets WHERE id = $1",
    uuid.UUID(asset_id_string),  # don't do this
)
```

**Validate UUIDs in the route handler before the query:**
```python
def _parse_uuid(value: str, field: str = "id") -> str:
    try:
        return str(uuid.UUID(value))
    except (ValueError, AttributeError):
        raise HTTPException(status_code=422, detail=f"Invalid UUID for '{field}': {value!r}")
```

---

## Pattern 2 — PostgreSQL array columns (e.g. `applies_to asset_type[]`)

asyncpg requires a Python `list` for array parameters. The double-cast pattern
`$1::text[]::asset_type[]` is required when inserting into an enum array column.

```python
# CORRECT — Python list + double cast
await conn.execute(
    "UPDATE geofences SET applies_to = $1::text[]::asset_type[] WHERE id = $2::uuid",
    list(body.applies_to),   # must be list, not tuple or set
    geofence_id,
)

# WRONG — will raise DataError
await conn.execute(
    "UPDATE geofences SET applies_to = $1 WHERE id = $2::uuid",
    body.applies_to,   # FastAPI may give a list, but the cast is missing
    geofence_id,
)
```

**Reading array columns back:**
```python
# asyncpg returns PostgreSQL arrays as Python lists automatically
applies_to = list(row["applies_to"] or [])  # guard against NULL
```

---

## Pattern 3 — PostGIS GeoJSON round-trip

Always use `ST_AsGeoJSON()` to read geometry and parse with `json.loads()`.
Never return the raw WKB bytes that asyncpg returns for geometry columns.

```python
# In SELECT:
"ST_AsGeoJSON(boundary) AS geometry"

# In Python:
geometry = json.loads(row["geometry"]) if row["geometry"] else None
```

**Writing geometry from GeoJSON coordinates:**
```python
# Build WKT from exterior ring coordinates
coord_pairs = ", ".join(f"{lon} {lat}" for lon, lat in body.coordinates)
wkt = f"POLYGON(({coord_pairs}))"

# In INSERT/UPDATE:
"ST_SetSRID(ST_GeomFromText($1), 4326)"
# param: wkt string
```

---

## Pattern 4 — PostgreSQL trigger RAISE formatting

plpgsql `RAISE` does **not** support C-style format specifiers like `%.0f`, `%.2f`.
It only supports `%` as a positional substitution marker (equivalent to `%s`).

```sql
-- WRONG — produces literal '.0f' suffix in output
RAISE WARNING 'Speed: %.0f km/hr', v_speed_kmh;
-- output: "Speed: 5617.810530152716.0f km/hr"

-- CORRECT — use %s with explicit round() cast
RAISE WARNING 'Speed: % km/hr (max %)', round(v_speed_kmh::numeric), round(v_max::numeric);
-- output: "Speed: 5618 km/hr (max 900)"

-- For decimal places, use round() with scale:
RAISE WARNING 'Elapsed: % seconds', round(v_elapsed_s::numeric, 1);
-- output: "Elapsed: 669.0 seconds"
```

**Rule:** Any float in a plpgsql RAISE must go through `round(value::numeric)` or
`round(value::numeric, N)` for decimal places. Never use `%.Nf` format specifiers.

---

## Pattern 5 — asyncpg `execute()` result string

`conn.execute()` returns a command tag string, not a row count integer.
Always compare against the full string.

```python
result = await conn.execute(
    "UPDATE geofences SET is_active = false WHERE id = $1::uuid ...",
    geofence_id,
)

# CORRECT
if result == "UPDATE 0":
    raise HTTPException(404)

# WRONG — result is a string, not int
if result == 0:
    ...
```

---

## Pattern 6 — jsonb parameters

Pass `json.dumps(dict)` as a string — asyncpg serializes it correctly with `::jsonb` cast.

```python
# CORRECT
await conn.execute(
    "UPDATE operations SET metadata = $1::jsonb WHERE id = $2::uuid",
    json.dumps(body.metadata),
    operation_id,
)

# WRONG — asyncpg may not serialize dict → jsonb automatically
await conn.execute(
    "UPDATE operations SET metadata = $1 WHERE id = $2::uuid",
    body.metadata,   # dict
    operation_id,
)
```

---

## Pattern 7 — Enum parameters

Cast enum values explicitly with `::enum_type_name`. Never rely on implicit casting.

```python
# CORRECT
await conn.execute(
    "UPDATE operations SET status = $1::operation_status WHERE id = $2::uuid",
    "active",   # plain string
    operation_id,
)

# CORRECT — operation_type
await conn.execute(
    "INSERT INTO operations (type) VALUES ($1::operation_type)",
    "patrol",
)
```

---

## Anti-patterns (never do these)

| Anti-pattern | Why it fails |
|---|---|
| `SET LOCAL` without `LOCAL` keyword | Session-level var bleeds across PgBouncer connections |
| Query before `SET LOCAL app.current_tenant` | RLS returns empty set silently, no error |
| `conn.prepare()` with PgBouncer transaction mode | Named prepared statements not supported |
| `asyncpg.Pool.execute()` outside transaction | Not atomic; RLS tenant context not set |
| String interpolation of user input into SQL | SQL injection — always use `$N` parameters |
| `uuid.UUID(str)` as asyncpg param | Use `str` + `::uuid` cast in SQL instead |
