# SENTINEL — RLS Contract

> The operational contract between PgBouncer, the application, and PostgreSQL RLS.
> Violating any clause breaks tenant isolation. There are no partial violations.

---

## The Contract

**Every database write or read that touches tenant-scoped data must execute inside a
transaction that begins with `SET LOCAL app.current_tenant = '<verified_tenant_id>'`
as its first statement.**

No exceptions. No convenience paths. No "we'll add it later."

---

## Infrastructure Configuration

### PgBouncer

```ini
; infra/pgbouncer/pgbouncer.ini
;
; CRITICAL: pool_mode MUST be transaction, not session.
;
; SENTINEL's RLS tenant isolation depends on SET LOCAL inside each transaction.
; SET LOCAL scopes a variable to the current transaction boundary.
; When the transaction commits or rolls back, the variable is unset.
;
; In transaction pooling mode, PgBouncer returns the connection to the pool
; after COMMIT. The next client using that connection begins a fresh transaction
; with no session variables from the previous client — SET LOCAL has already died.
;
; In session pooling mode, a single PostgreSQL session is held for the duration
; of a PgBouncer client session. SET LOCAL variables die at transaction commit,
; meaning they must be re-set on every transaction anyway — but session pooling
; does not scale and creates a false sense of safety if developers start using
; session-level SET instead of SET LOCAL.
;
; transaction pooling + SET LOCAL = correct and scalable
; session pooling + SET = dangerous (doesn't scale, leaks on misconfiguration)
; session pooling + SET LOCAL = correct but doesn't scale
; transaction pooling + SET = DATA LEAK (previous tenant bleeds to next request)
;
; Do not change pool_mode without reading trust_chain.md in full.
pool_mode = transaction

[databases]
sentinel = host=postgres port=5432 dbname=sentinel

[pgbouncer]
listen_addr = 0.0.0.0
listen_port = 5432
auth_type = scram-sha-256
auth_file = /etc/pgbouncer/userlist.txt
max_client_conn = 200
default_pool_size = 20
```

---

## Application Pattern

The single correct pattern. Implemented in `api/sentinel/db/connection.py`.

```python
@asynccontextmanager
async def tenant_transaction(
    tenant_id: str,
    user_id: str,
) -> AsyncGenerator[asyncpg.Connection, None]:
    async with _pool.acquire() as conn:
        async with conn.transaction():
            # First. Always. Before any query.
            await conn.execute("SET LOCAL app.current_tenant = $1", tenant_id)
            await conn.execute("SET LOCAL app.current_user_id = $1", user_id)
            yield conn
        # Transaction commits here. SET LOCAL values are gone.
    # Connection returns to PgBouncer pool. Clean for next client.
```

Callers receive `conn` only after both `SET LOCAL` calls have executed. There is no way to use `tenant_transaction()` and execute a query before the tenant is set.

---

## PostgreSQL RLS Policies

The standard policy template applied to every tenant-scoped table:

```sql
-- Template — applied in each table's migration
ALTER TABLE <table_name> ENABLE ROW LEVEL SECURITY;

-- Restrictive isolation policy
CREATE POLICY <table_name>_tenant_isolation ON <table_name>
    AS RESTRICTIVE
    USING (tenant_id = current_tenant_id());

-- current_tenant_id() is defined in 000003_rls_bootstrap.up.sql:
--
-- CREATE OR REPLACE FUNCTION current_tenant_id() RETURNS uuid AS $$
--     SELECT NULLIF(current_setting('app.current_tenant', true), '')::uuid;
-- $$ LANGUAGE sql STABLE SECURITY DEFINER;
--
-- If app.current_tenant is unset (empty string or NULL), current_tenant_id()
-- returns NULL. The policy tenant_id = NULL evaluates to NULL (not TRUE).
-- The row is not returned. This is the safe default — no tenant context means
-- no data. The policy fails closed.
```

### Why RESTRICTIVE?

PostgreSQL RLS has two policy types:
- `PERMISSIVE` (default): Row is visible if ANY permissive policy passes
- `RESTRICTIVE`: Row is visible only if ALL restrictive policies pass AND at least one permissive policy passes

Using `RESTRICTIVE` means the tenant isolation check cannot be overridden by any other policy. A future developer adding a "show all assets" permissive policy for debugging cannot accidentally bypass tenant isolation — the restrictive policy still runs.

---

## Privileged Roles

Some components bypass RLS legitimately:

| Role | Tables | Bypass Mechanism | Justification |
|---|---|---|---|
| `sentinel_daemon` | `asset_positions` | `BYPASSRLS` attribute | C daemon writes positions without a JWT context |
| `sentinel_joc` | All tenant tables (SELECT only) | Granted `SELECT` without RLS | JOC reads across tenants — see `000014_joc_grants.up.sql` |
| `sentinel_migration` | All | Superuser equivalent | Schema migrations only — never used at runtime |
| `sentinel_worker` | `threat_events`, `audit_log`, `asset_positions` | `BYPASSRLS` attribute | Workers process data across tenants for heatmap/AAR |

`BYPASSRLS` is not granted to the application role (`sentinel_api`). The application role always executes under RLS.

---

## Verification Tests

`api/tests/test_rls.py` — run with `make test-rls`:

```python
# Test 1: Tenant A cannot see Tenant B's assets
# Insert one asset under tenant A, one under tenant B.
# Query as tenant A. Assert exactly one row returned.
# Assert the returned row belongs to tenant A.

# Test 2: No tenant context returns no rows
# Execute SELECT * FROM assets with no SET LOCAL.
# Assert zero rows returned (not an error — a safe empty result).

# Test 3: JOC sees both tenants' assets
# Query as JOC role. Assert both rows returned.

# Test 4: Forged tenant_id in JWT returns correct tenant's data only
# Forge a JWT claiming tenant B's ID (signature will fail at step 3).
# Assert 401 is returned before any DB query.

# Test 5: Deactivated tenant JWT is rejected
# Use a valid but unexpired JWT for a deactivated tenant.
# Assert 401 — not 200 with empty data.
```

These tests are run on every CI push. A failure in `test_rls.py` blocks merge. There is no override.

---

## Audit Trail

Every query executed under a tenant context is logged to `audit_log` with:
- `tenant_id` — from `app.current_tenant`
- `user_id` — from `app.current_user_id`
- `action` — the operation type
- `table_name` and `row_id` — what was accessed
- `recorded_at` — timestamp
- `prev_hash` / `this_hash` — hash chain linkage

The audit log itself has RLS disabled. It is append-only (UPDATE and DELETE are blocked by trigger). It is readable only by `sentinel_joc` and `sentinel_migration` roles, not by `sentinel_api`.
