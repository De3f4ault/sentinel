"""
SENTINEL database connection management.

CRITICAL CONTRACT
-----------------
Every database operation touching tenant-scoped data must execute inside a
transaction that begins with SET LOCAL app.current_tenant = '<verified_tenant_id>'
as its first statement, before any query.

SET LOCAL scopes the variable to the current transaction. When the transaction
commits or rolls back, the variable is unset. This is safe with PgBouncer in
transaction pooling mode — the next client to use this connection will not
inherit our tenant context.

NEVER use SET (without LOCAL) — this sets a session-level variable that persists
across transactions in PgBouncer transaction mode, causing tenant context to
bleed to unrelated requests.

NEVER execute a query before SET LOCAL completes — the RLS policies call
current_tenant_id() on every row access, and if that function returns NULL
(because app.current_tenant is unset), the restrictive policy returns no rows.
A query before SET LOCAL returns an empty result silently — not an error.

See docs/architecture/rls_contract.md for the full contract specification.
See docs/architecture/trust_chain.md for how tenant_id reaches this module.
"""

from contextlib import asynccontextmanager
from typing import AsyncGenerator

import asyncpg

from sentinel.config import settings

# Module-level pool — initialised once at startup via init_pool()
_pool: asyncpg.Pool | None = None


async def init_pool() -> None:
    """
    Initialise the asyncpg connection pool.

    Called once during FastAPI lifespan startup. The pool connects through
    PgBouncer, which must be configured with pool_mode = transaction.
    See infra/pgbouncer/pgbouncer.ini.
    """
    global _pool
    _pool = await asyncpg.create_pool(
        dsn=settings.database_url,
        min_size=2,
        max_size=10,
        command_timeout=30,
        # Disable statement caching — PgBouncer transaction mode is incompatible
        # with PostgreSQL named prepared statements. asyncpg caches prepared
        # statements by default; that cache must be disabled when using
        # PgBouncer in transaction mode.
        statement_cache_size=0,
    )


async def close_pool() -> None:
    """Close the connection pool. Called during FastAPI lifespan shutdown."""
    if _pool is not None:
        await _pool.close()


@asynccontextmanager
async def tenant_transaction(
    tenant_id: str,
    user_id: str,
    clearance: str = "UNCLASSIFIED",
) -> AsyncGenerator[asyncpg.Connection, None]:
    """
    Acquire a connection and open a transaction scoped to a single tenant.

    The SET LOCAL calls are the first statements in every transaction.
    Callers receive `conn` only after all SET LOCAL calls have succeeded.
    There is no way to use this context manager and execute a query before
    the tenant context is established.

    Usage:
        async with tenant_transaction(tenant_id, user_id, user.clearance) as conn:
            rows = await conn.fetch("SELECT * FROM geofences")
            # RLS enforces tenant isolation AND clearance level.

    The transaction commits when the context manager exits normally.
    It rolls back if an exception is raised inside the block.
    Either way, the SET LOCAL values die at the transaction boundary.
    The connection is returned to PgBouncer clean.

    Args:
        tenant_id:  UUID string from a cryptographically verified JWT claim.
                    Must not come from user-supplied request data directly.
        user_id:    UUID string of the authenticated user (for audit logging).
        clearance:  Clearance level string from JWT ('UNCLASSIFIED',
                    'CONFIDENTIAL', 'SECRET'). Defaults to 'UNCLASSIFIED'
                    so existing call sites without the argument remain safe.
                    Used by clearance_level() RLS policy (migration 000028).
    """
    assert _pool is not None, (
        "Database pool is not initialised. "
        "Ensure init_pool() is called during application startup."
    )

    # Allowlist clearance values — never interpolate arbitrary strings
    _VALID_CLEARANCE = {"UNCLASSIFIED", "CONFIDENTIAL", "SECRET", "TOP_SECRET"}
    safe_clearance = clearance if clearance in _VALID_CLEARANCE else "UNCLASSIFIED"

    async with _pool.acquire() as conn:
        async with conn.transaction():
            # Security boundary: these statements must be first.
            # SET LOCAL does not accept $N params — values are from verified
            # JWT claims or the allowlist above, safe to interpolate.
            await conn.execute(f"SET LOCAL app.current_tenant = '{tenant_id}'")
            await conn.execute(f"SET LOCAL app.current_user_id = '{user_id}'")
            await conn.execute(f"SET LOCAL app.current_clearance = '{safe_clearance}'")
            yield conn


@asynccontextmanager
async def joc_transaction(
    user_id: str,
) -> AsyncGenerator[asyncpg.Connection, None]:
    """
    Acquire a connection for a Joint Operations Commander query.

    JOC queries do NOT set app.current_tenant. The JOC PostgreSQL role
    (sentinel_joc) has been granted SELECT on all tenant tables without RLS.
    This is enforced at the PostgreSQL privilege layer, not here.

    JOC connections are read-only. Writes will fail at the database privilege
    level — this function does not additionally enforce that constraint.

    All JOC queries are logged with a 'JOC' role marker in the audit log.
    See docs/architecture/trust_chain.md — "The JOC Exception".

    Args:
        user_id: UUID string of the authenticated JOC user.
    """
    assert _pool is not None, "Database pool is not initialised."

    async with _pool.acquire() as conn:
        async with conn.transaction():
            # Switch to sentinel_joc role — enables JOC permissive RLS policies.
            # Requires GRANT sentinel_joc TO sentinel_api (see migration 000023).
            # SET LOCAL ROLE is scoped to this transaction — safe with PgBouncer.
            await conn.execute("SET LOCAL ROLE sentinel_joc")
            await conn.execute(f"SET LOCAL app.current_user_id = '{user_id}'")
            yield conn


@asynccontextmanager
async def system_transaction() -> AsyncGenerator[asyncpg.Connection, None]:
    """
    Acquire a connection for system-level operations without tenant context.

    Used by: Procrastinate workers, health checks, audit log verification.
    NOT for use in request handlers — use tenant_transaction() instead.

    The caller is responsible for ensuring this is appropriate for the
    operation being performed.
    """
    assert _pool is not None, "Database pool is not initialised."

    async with _pool.acquire() as conn:
        async with conn.transaction():
            yield conn
