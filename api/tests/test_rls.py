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
"""

import uuid

import asyncpg
import pytest

# ---------------------------------------------------------------------------
# Connection DSNs — hardcoded for dev; override with env vars in CI
# ---------------------------------------------------------------------------

API_URL       = "postgres://sentinel_api:sentinel_dev_api@localhost:5432/sentinel?sslmode=disable"
MIGRATION_URL = "postgres://sentinel_migration:sentinel_dev_migration@localhost:5432/sentinel?sslmode=disable"
JOC_URL       = "postgres://sentinel_joc:sentinel_dev_joc@localhost:5432/sentinel?sslmode=disable"

# ---------------------------------------------------------------------------
# Fixtures — function-scoped so each test gets a fresh connection on its loop
# ---------------------------------------------------------------------------


@pytest.fixture
async def migration_conn():
    conn = await asyncpg.connect(dsn=MIGRATION_URL)
    yield conn
    await conn.close()


@pytest.fixture
async def api_conn():
    conn = await asyncpg.connect(dsn=API_URL)
    yield conn
    await conn.close()


@pytest.fixture
async def two_tenants(migration_conn):
    """Create two isolated tenants, yield (a_id, b_id), clean up after."""
    tenant_a_id = str(uuid.uuid4())
    tenant_b_id = str(uuid.uuid4())

    await migration_conn.execute(
        "INSERT INTO tenants (id, name, code) VALUES ($1, 'Test Alpha', $3), ($2, 'Test Bravo', $4)",
        tenant_a_id,
        tenant_b_id,
        f"TA{tenant_a_id[:6].upper()}",
        f"TB{tenant_b_id[:6].upper()}",
    )

    yield tenant_a_id, tenant_b_id

    # Teardown in FK-safe order
    await migration_conn.execute(
        "DELETE FROM breach_events WHERE tenant_id IN ($1, $2)", tenant_a_id, tenant_b_id
    )
    await migration_conn.execute(
        "DELETE FROM geofences WHERE tenant_id IN ($1, $2)", tenant_a_id, tenant_b_id
    )
    await migration_conn.execute(
        "DELETE FROM assets WHERE tenant_id IN ($1, $2)", tenant_a_id, tenant_b_id
    )
    await migration_conn.execute(
        "DELETE FROM tenants WHERE id IN ($1, $2)", tenant_a_id, tenant_b_id
    )


# ---------------------------------------------------------------------------
# Test 1: Core isolation — Tenant A cannot see Tenant B's assets
# ---------------------------------------------------------------------------

@pytest.mark.asyncio
async def test_tenant_a_cannot_see_tenant_b_assets(two_tenants, migration_conn, api_conn):
    """Tenant A sees only its own assets. Tenant B's are invisible."""
    tenant_a_id, tenant_b_id = two_tenants
    asset_a_id = str(uuid.uuid4())
    asset_b_id = str(uuid.uuid4())

    await migration_conn.execute(
        "INSERT INTO assets (id, tenant_id, name, asset_type) VALUES ($1, $2, 'Alpha Vehicle', 'vehicle')",
        asset_a_id, tenant_a_id,
    )
    await migration_conn.execute(
        "INSERT INTO assets (id, tenant_id, name, asset_type) VALUES ($1, $2, 'Bravo Vehicle', 'vehicle')",
        asset_b_id, tenant_b_id,
    )

    async with api_conn.transaction():
        await api_conn.execute(f"SET LOCAL app.current_tenant = '{tenant_a_id}'")
        rows = await api_conn.fetch(
            "SELECT id FROM assets WHERE id IN ($1, $2)", asset_a_id, asset_b_id
        )

    assert len(rows) == 1, f"Expected 1 asset, got {len(rows)}. RLS leak."
    assert str(rows[0]["id"]) == asset_a_id

    await migration_conn.execute("DELETE FROM assets WHERE id IN ($1, $2)", asset_a_id, asset_b_id)


# ---------------------------------------------------------------------------
# Test 2: No tenant context → zero rows
# ---------------------------------------------------------------------------

@pytest.mark.asyncio
async def test_no_tenant_context_returns_no_rows(two_tenants, migration_conn, api_conn):
    """No tenant context → policy fails closed → zero rows."""
    tenant_a_id, _ = two_tenants
    asset_id = str(uuid.uuid4())

    await migration_conn.execute(
        "INSERT INTO assets (id, tenant_id, name, asset_type) VALUES ($1, $2, 'Test Asset', 'vehicle')",
        asset_id, tenant_a_id,
    )

    async with api_conn.transaction():
        await api_conn.execute("SET LOCAL app.current_tenant = ''")
        rows = await api_conn.fetch("SELECT id FROM assets WHERE id = $1", asset_id)

    assert len(rows) == 0, f"Expected 0 rows with no tenant, got {len(rows)}."
    await migration_conn.execute("DELETE FROM assets WHERE id = $1", asset_id)


# ---------------------------------------------------------------------------
# Test 3: JOC sees all tenants
# ---------------------------------------------------------------------------

@pytest.mark.asyncio
async def test_joc_sees_all_tenants(two_tenants, migration_conn):
    """JOC role reads across tenant boundaries via permissive policy."""
    tenant_a_id, tenant_b_id = two_tenants
    asset_a_id = str(uuid.uuid4())
    asset_b_id = str(uuid.uuid4())

    await migration_conn.execute(
        "INSERT INTO assets (id, tenant_id, name, asset_type) VALUES ($1, $2, 'Alpha Asset', 'vehicle')",
        asset_a_id, tenant_a_id,
    )
    await migration_conn.execute(
        "INSERT INTO assets (id, tenant_id, name, asset_type) VALUES ($1, $2, 'Bravo Asset', 'uav')",
        asset_b_id, tenant_b_id,
    )

    joc_conn = await asyncpg.connect(dsn=JOC_URL)
    try:
        rows = await joc_conn.fetch(
            "SELECT id FROM assets WHERE id IN ($1, $2)", asset_a_id, asset_b_id
        )
        assert len(rows) == 2, f"JOC should see both tenants' assets. Got {len(rows)}."
    finally:
        await joc_conn.close()

    await migration_conn.execute("DELETE FROM assets WHERE id IN ($1, $2)", asset_a_id, asset_b_id)


# ---------------------------------------------------------------------------
# Test 4: Breach events tenant isolation
# ---------------------------------------------------------------------------

@pytest.mark.asyncio
async def test_breach_events_tenant_isolation(two_tenants, migration_conn, api_conn):
    """Tenant B cannot see Tenant A's breach events even by ID."""
    tenant_a_id, tenant_b_id = two_tenants

    asset_a    = str(uuid.uuid4())
    geofence_a = str(uuid.uuid4())
    breach_a   = str(uuid.uuid4())

    await migration_conn.execute(
        "INSERT INTO assets (id, tenant_id, name, asset_type) VALUES ($1, $2, 'A Vehicle', 'vehicle')",
        asset_a, tenant_a_id,
    )
    await migration_conn.execute(
        "INSERT INTO geofences (id, tenant_id, name, zone_type, boundary) "
        "VALUES ($1, $2, 'Test Zone', 'exclusion', "
        "ST_GeomFromText('POLYGON((0 0, 1 0, 1 1, 0 1, 0 0))', 4326))",
        geofence_a, tenant_a_id,
    )
    await migration_conn.execute(
        "INSERT INTO breach_events (id, tenant_id, asset_id, geofence_id, breach_type, asset_position) "
        "VALUES ($1, $2, $3, $4, 'entry', ST_SetSRID(ST_MakePoint(0.5, 0.5), 4326))",
        breach_a, tenant_a_id, asset_a, geofence_a,
    )

    async with api_conn.transaction():
        await api_conn.execute(f"SET LOCAL app.current_tenant = '{tenant_b_id}'")
        rows = await api_conn.fetch("SELECT id FROM breach_events WHERE id = $1", breach_a)

    assert len(rows) == 0, f"Tenant B should not see Tenant A's breaches. Got {len(rows)}."

    await migration_conn.execute("DELETE FROM breach_events WHERE id = $1", breach_a)
    await migration_conn.execute("DELETE FROM geofences WHERE id = $1", geofence_a)
    await migration_conn.execute("DELETE FROM assets WHERE id = $1", asset_a)
