# SENTINEL — Trust Chain

> The complete sequence from client credential to row-level data access.
> Every step is specified. Every break point is named.
> Written before any authentication code is implemented.

---

## The Sequence

```
1.  Client presents Bearer JWT in Authorization header
2.  FastAPI middleware intercepts — before any route handler executes
3.  JWT signature is verified against the known public key
4.  JWT claims are extracted (sub, tenant_id, roles, exp, classification_ceiling)
5.  exp claim is checked — expired tokens rejected before any DB contact
6.  roles are resolved to SENTINEL RBAC levels
7.  Connection acquired from PgBouncer pool (transaction mode)
8.  Transaction opened: BEGIN
9.  SET LOCAL app.current_tenant = '<tenant_id from verified claims>'
10. SET LOCAL app.current_user_id = '<sub from verified claims>'
11. All queries in this transaction execute under these session variables
12. RLS policies call current_tenant_id() — reads app.current_tenant
13. COMMIT — SET LOCAL values die at transaction boundary
14. Connection returned to PgBouncer pool — clean for next client
```

This is not convention. It is a contract enforced by `api/sentinel/db/connection.py`.

---

## The Break Points

Every step above has a specific failure mode. A senior engineer will probe these.

### Break Point: Step 3 — Decode Without Verify

**Vulnerable code:**
```python
# WRONG — never do this
payload = jwt.decode(token, options={"verify_signature": False})
tenant_id = payload["tenant_id"]
```

**Effect:** An attacker crafts a JWT claiming any `tenant_id`. No signature is checked. The forged tenant_id is set on the DB connection. RLS grants access to that tenant's data.

**Correct code:** Signature is always verified against the public key before any claim is read.

---

### Break Point: Step 9 — Session SET Instead of SET LOCAL

**Vulnerable code:**
```python
# WRONG — leaks tenant context through PgBouncer
await conn.execute("SET app.current_tenant = $1", tenant_id)
```

**Effect:** `SET` (without `LOCAL`) sets a session-level variable. PgBouncer in transaction pooling mode reuses connections across different requests. The next request on this connection inherits the previous request's `app.current_tenant`. That request's RLS executes under the wrong tenant.

**Correct code:** Always `SET LOCAL` — scopes the variable to the current transaction.

---

### Break Point: Step 9 — SET LOCAL After First Query

**Vulnerable code:**
```python
async with conn.transaction():
    rows = await conn.fetch("SELECT * FROM assets")  # RLS not yet set
    await conn.execute("SET LOCAL app.current_tenant = $1", tenant_id)
```

**Effect:** The first query executes with no tenant context. `current_tenant_id()` returns NULL. The RLS policy `tenant_id = current_tenant_id()` returns no rows — but only if the policy uses `=`. If the policy is permissive rather than restrictive, this could leak data.

**Correct code:** `SET LOCAL` is always the first statement in every transaction, before any query. Enforced by `tenant_transaction()` context manager — callers cannot execute queries before the tenant is set.

---

### Break Point: PgBouncer in Session Pooling Mode

**Vulnerable configuration:**
```ini
; pgbouncer.ini — WRONG
pool_mode = session
```

**Effect:** Session pooling assigns one PostgreSQL connection per client session. `SET LOCAL` inside a transaction dies at transaction boundary — but the session is long-lived. A different transaction on the same session inherits nothing from the `SET LOCAL`. This sounds safer, but session pooling does not scale and creates a different class of subtle bugs.

**The real danger:** An operator reads that `SET LOCAL` dies at transaction boundary and thinks "I can use session pooling and just set it once at session start." This is wrong. Session start happens at PgBouncer connection time, not at client authentication time.

**Correct configuration:** `pool_mode = transaction`. `SET LOCAL` is issued inside every transaction. Session context is always fresh.

---

### Break Point: JWT Tenant ID Not Cross-Referenced Against Database

**Subtle vulnerability:**
```python
# The JWT says tenant_id = "abc123"
# But tenant "abc123" is deactivated or deleted
# We set it on the connection anyway
await conn.execute("SET LOCAL app.current_tenant = $1", tenant_id_from_jwt)
```

**Effect:** A deactivated tenant's JWT (not yet expired) can still query data if RLS only checks tenant_id equality, not tenant active status.

**Correct design:** On JWT validation, the tenant's active status is checked in the database before the JWT is accepted. A deactivated tenant's requests are rejected at the auth middleware layer, not silently filtered by RLS.

---

## The JOC Exception

The Joint Operations Commander role has cross-tenant read access. This is not a trust chain exception — it is a different trust chain:

```
1.  JWT claims include role = 'JOC'
2.  Middleware detects JOC role
3.  JOC requests route to joc.py router (separate from tenant routers)
4.  joc.py uses a different connection helper: joc_transaction()
5.  joc_transaction() does NOT set app.current_tenant
6.  JOC queries execute without RLS tenant filtering
7.  JOC can read all tenants' data — but cannot write
8.  All JOC queries are additionally logged with role='JOC' in audit_log
```

The JOC connection executes as a PostgreSQL role (`sentinel_joc`) that has been granted SELECT on all tenant tables via `000014_joc_grants.up.sql`. Write operations by the JOC role are rejected at the PostgreSQL privilege level, not in application code.

---

## Cryptographic Assumptions

| Assumption | Value |
|---|---|
| JWT algorithm | RS256 (asymmetric) — HS256 is not acceptable (shared secret) |
| Public key source | Loaded from file at startup, not fetched from network at runtime |
| Key rotation | New public key added to verification set; old key retained until all tokens signed with it have expired |
| Token lifetime | 1 hour maximum; refresh tokens have longer lifetime but narrower scope |

---

## Verification

The trust chain can be tested end-to-end without a real auth server:

```bash
# Generate a test JWT signed with the test private key
make generate-test-jwt TENANT=tenant-a-uuid ROLE=Commander

# Attempt to access tenant-b data with tenant-a token — must return 0 rows
make test-rls

# Attempt to access with unsigned/forged JWT — must return 401
make test-jwt-forgery
```

`api/tests/test_jwt_trust_chain.py` covers steps 1-11 of the sequence above with explicit assertions at each break point.
