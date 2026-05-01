"""
RLS isolation tests — the most important test suite in SENTINEL.

These tests verify that the PostgreSQL Row-Level Security policies correctly
prevent data from leaking between tenants. They test the security boundary
at the database engine level, not at the application level.

A passing test suite here means: no application layer bug can leak one
tenant's data to another. The boundary is enforced by PostgreSQL, not by
conditional logic in Python.

Run individually with: make test-rls
Run in CI: fails on any leak, blocks merge, no override.

Test structure:
  - Each test sets up isolation using direct database connections
  - Tests do NOT go through the FastAPI layer (testing the DB boundary directly)
  - Each test tears down its own data
"""

import asyncio
import uuid
import pytest
import asyncpg
import os

# ---------------------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------------------

DATABASE_URL = os.environ["SENTINEL_DATABASE_URL"]
DATABASE_URL_MIGRATION = os.environ.get(
    "SENTINEL_DATABASE_URL_MIGRATION", DATABASE_URL
)


@pytest.fixture(scope="session")
def event_loop():
    loop = asyncio.new_event_loop()
    yield loop
    loop.close()


@pytest.fixture(scope="session")
async def migration_conn():
    """Direct connection with full privileges for test setup/teardown."""
    conn = await asyncpg.connect(dsn=DATABASE_URL_MIGRATION)
    yield conn
    await conn.close()


@pytest.fixture
async def two_tenants(migration_conn):
    """Create two isolated tenants. Yield (tenant_a_id, tenant_b_id). Clean up after."""
    tenant_a_id = str(uuid.uuid4())
    tenant_b_id = str(uuid.uuid4())

    await migration_conn.execute(
        "INSERT INTO tenants (id, name, code) VALUES ($1, 'Tenant Alpha', 'ALPHA'), ($2, 'Tenant Bravo', 'BRAVO')",
        tenant_a_id,
        tenant_b_id,
    )

    yield tenant_a_id, tenant_b_id

    # Teardown — delete in reverse FK order
    await migration_conn.execute(
        "DELETE FROM assets WHERE tenant_id IN ($1, $2)", tenant_a_id, tenant_b_id
    )
    await migration_conn.execute(
        "DELETE FROM tenants WHERE id IN ($1, $2)", tenant_a_id, tenant_b_id
    )


@pytest.fixture
async def api_conn():
    """Connection authenticated as sentinel_api role — executes under RLS."""
    conn = await asyncpg.connect(dsn=DATABASE_URL)
    yield conn
    await conn.close()


# ---------------------------------------------------------------------------
# Test 1: Core isolation — Tenant A cannot see Tenant B's assets
# ---------------------------------------------------------------------------

@pytest.mark.asyncio
async def test_tenant_a_cannot_see_tenant_b_assets(two_tenants, migration_conn, api_conn):
    """
    The fundamental RLS guarantee: querying as Tenant A returns only Tenant A's
    assets. Tenant B's assets are invisible — not returned, not an error.

    This test documents the MOST IMPORTANT INVARIANT in SENTINEL.
    """
    tenant_a_id, tenant_b_id = two_tenants
    asset_a_id = str(uuid.uuid4())
    asset_b_id = str(uuid.uuid4())

    # Insert one asset under each tenant (bypassing RLS via migration_conn)
    await migration_conn.execute(
        "INSERT INTO assets (id, tenant_id, name, asset_type) VALUES ($1, $2, 'Alpha Vehicle', 'vehicle')",
        asset_a_id, tenant_a_id,
    )
    await migration_conn.execute(
        "INSERT INTO assets (id, tenant_id, name, asset_type) VALUES ($1, $2, 'Bravo Vehicle', 'vehicle')",
        asset_b_id, tenant_b_id,
    )

    # Query as Tenant A — must see exactly one asset, and it must be Tenant A's
    async with api_conn.transaction():
        await api_conn.execute("SET LOCAL app.current_tenant = $1", tenant_a_id)
        rows = await api_conn.fetch("SELECT id, tenant_id, name FROM assets")

    assert len(rows) == 1, (
        f"Expected 1 asset (Tenant A's), got {len(rows)}. "
        f"RLS may have leaked Tenant B's data."
    )
    assert str(rows[0]["id"]) == asset_a_id
    assert str(rows[0]["tenant_id"]) == tenant_a_id
    assert rows[0]["name"] == "Alpha Vehicle"

    # Cleanup
    await migration_conn.execute("DELETE FROM assets WHERE id IN ($1, $2)", asset_a_id, asset_b_id)


# ---------------------------------------------------------------------------
# Test 2: No tenant context returns no rows (not an error, not wrong rows)
# ---------------------------------------------------------------------------

@pytest.mark.asyncio
async def test_no_tenant_context_returns_no_rows(two_tenants, migration_conn, api_conn):
    """
    With no app.current_tenant set, current_tenant_id() returns NULL.
    The RLS policy: tenant_id = NULL evaluates to NULL (not TRUE).
    The policy fails CLOSED — no data is returned.

    This is the safe default. No context = no data.
    An unauthenticated or misconfigured request cannot read anything.
    """
    tenant_a_id, tenant_b_id = two_tenants
    asset_id = str(uuid.uuid4())

    await migration_conn.execute(
        "INSERT INTO assets (id, tenant_id, name, asset_type) VALUES ($1, $2, 'Test Asset', 'vehicle')",
        asset_id, tenant_a_id,
    )

    # Query WITHOUT setting tenant context
    async with api_conn.transaction():
        # Explicitly clear any lingering context
        await api_conn.execute("SET LOCAL app.current_tenant = ''")
        rows = await api_conn.fetch("SELECT id FROM assets")

    assert len(rows) == 0, (
        f"Expected 0 rows with no tenant context, got {len(rows)}. "
        f"RLS policy is not failing closed."
    )

    await migration_conn.execute("DELETE FROM assets WHERE id = $1", asset_id)


# ---------------------------------------------------------------------------
# Test 3: JOC sees all tenants' assets
# ---------------------------------------------------------------------------

@pytest.mark.asyncio
async def test_joc_sees_all_tenants(two_tenants, migration_conn):
    """
    The Joint Operations Commander reads across tenant boundaries.
    This is enforced by PostgreSQL GRANT SELECT on assets TO sentinel_joc,
    not by bypassing RLS — the JOC role simply has GRANT access.
    """
    tenant_a_id, tenant_b_id = two_tenants
    asset_a_id = str(uuid.uuid4())
    asset_b_id = str(uuid.uuid4())

    await migration_conn.execute(
        "INSERT INTO assets (id, tenant_id, name, asset_type) VALUES ($1, $2, 'Alpha Asset', 'vehicle'), ($3, $4, 'Bravo Asset', 'uav')",
        asset_a_id, tenant_a_id, asset_b_id, tenant_b_id,
    )

    # Connect as JOC role
    joc_conn = await asyncpg.connect(dsn=DATABASE_URL.replace("sentinel_api", "sentinel_joc"))
    try:
        async with joc_conn.transaction():
            await joc_conn.execute("SET LOCAL app.current_user_id = $1", str(uuid.uuid4()))
            rows = await joc_conn.fetch(
                "SELECT id FROM assets WHERE id IN ($1, $2)",
                asset_a_id, asset_b_id,
            )
        assert len(rows) == 2, f"JOC should see both tenants' assets. Got {len(rows)}."
    finally:
        await joc_conn.close()

    await migration_conn.execute("DELETE FROM assets WHERE id IN ($1, $2)", asset_a_id, asset_b_id)


# ---------------------------------------------------------------------------
# Test 4: RLS on breach_events — tenant isolation
# ---------------------------------------------------------------------------

@pytest.mark.asyncio
async def test_breach_events_tenant_isolation(two_tenants, migration_conn, api_conn):
    """
    Breach events are isolated by tenant. A commander cannot see another
    tenant's breach alerts even if they know the breach event ID.
    """
    tenant_a_id, tenant_b_id = two_tenants

    # Create minimal assets and geofences for FK constraints
    asset_a = str(uuid.uuid4())
    geofence_a = str(uuid.uuid4())
    breach_a = str(uuid.uuid4())

    await migration_conn.execute(
        "INSERT INTO assets (id, tenant_id, name, asset_type) VALUES ($1, $2, 'A Vehicle', 'vehicle')",
        asset_a, tenant_a_id,
    )
    await migration_conn.execute(
        "INSERT INTO geofences (id, tenant_id, name, zone_type, boundary) "
        "VALUES ($1, $2, 'Test Zone', 'exclusion', ST_GeomFromText('POLYGON((0 0, 1 0, 1 1, 0 1, 0 0))', 4326))",
        geofence_a, tenant_a_id,
    )
    await migration_conn.execute(
        "INSERT INTO breach_events (id, tenant_id, asset_id, geofence_id, breach_type, asset_position) "
        "VALUES ($1, $2, $3, $4, 'entry', ST_SetSRID(ST_MakePoint(0.5, 0.5), 4326))",
        breach_a, tenant_a_id, asset_a, geofence_a,
    )

    # Query as Tenant B — must return zero rows even when querying by ID
    async with api_conn.transaction():
        await api_conn.execute("SET LOCAL app.current_tenant = $1", tenant_b_id)
        rows = await api_conn.fetch(
            "SELECT id FROM breach_events WHERE id = $1", breach_a
        )

    assert len(rows) == 0, (
        f"Tenant B should not see Tenant A's breach events. Got {len(rows)} rows."
    )

    # Cleanup
    await migration_conn.execute("DELETE FROM breach_events WHERE id = $1", breach_a)
    await migration_conn.execute("DELETE FROM geofences WHERE id = $1", geofence_a)
    await migration_conn.execute("DELETE FROM assets WHERE id = $1", asset_a)
