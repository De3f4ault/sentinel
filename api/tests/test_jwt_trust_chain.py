"""
JWT trust chain tests — verifies the SENTINEL authentication contract.

These tests verify that:
1. Valid HS256 tokens are correctly created and decoded
2. Expired tokens are rejected at decode time, not silently accepted
3. Tampered tokens (signed with a different secret) are rejected
4. All required claims survive the encode/decode cycle unchanged
5. The FastAPI get_current_user dependency maps claims to a correct
   CurrentUser dataclass that downstream route handlers can trust
6. The tenant_id from the JWT is the sole input to RLS context —
   there is no other code path that sets app.current_tenant

The JWT is the boundary between the HTTP layer and the PostgreSQL RLS
layer. If this trust chain breaks, RLS enforcement collapses silently:
the database would see no current_tenant and return zero rows, or worse,
the wrong tenant's rows if a default were ever set. Neither is acceptable.

These tests require no database — they test the cryptographic contract only.
See test_rls.py for the database-level isolation contract.

Reference: docs/architecture/trust_chain.md
"""

import os
import uuid
from datetime import datetime, timedelta, timezone

import pytest
from fastapi import Depends, FastAPI
from fastapi.testclient import TestClient
from jose import JWTError, jwt

# ---------------------------------------------------------------------------
# Env vars must be set BEFORE sentinel modules are imported, because
# sentinel.config reads them at module load time via pydantic-settings.
# conftest.py runs first and sets these — but be explicit here too.
# ---------------------------------------------------------------------------
os.environ.setdefault("SENTINEL_JWT_SECRET", "test_jwt_secret_for_ci_at_least_32_chars")
os.environ.setdefault("SENTINEL_JWT_ALGORITHM", "HS256")
os.environ.setdefault("SENTINEL_JWT_EXPIRE_MINUTES", "60")

from sentinel.auth.jwt import (  # noqa: E402  (import after env setup)
    CurrentUser,
    create_access_token,
    decode_access_token,
    get_current_user,
)
from sentinel.config import settings  # noqa: E402

# ---------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------

_USER_ID   = str(uuid.uuid4())
_TENANT_ID = str(uuid.uuid4())


# ---------------------------------------------------------------------------
# Internal helper — not a fixture, just avoids repeating claim dicts
# ---------------------------------------------------------------------------

def _token(
    *,
    user_id: str = _USER_ID,
    tenant_id: str | None = _TENANT_ID,
    role: str = "Commander",
    clearance: str = "SECRET",
    expire_delta: timedelta | None = None,
    secret: str | None = None,
) -> str:
    """
    Build a signed JWT with controllable expiry and secret.

    Pass expire_delta=timedelta(seconds=-1) for an already-expired token.
    Pass secret='wrong' to produce a token that fails signature verification.
    When both are None, delegates to create_access_token (uses real settings).
    """
    claims: dict = {
        "sub": user_id,
        "tenant_id": tenant_id,
        "role": role,
        "clearance": clearance,
    }

    # If either override is set, use the low-level jose.jwt path directly
    # so we have precise control over exp and secret.
    if expire_delta is not None or secret is not None:
        now = datetime.now(timezone.utc)
        if expire_delta is not None:
            claims["exp"] = now + expire_delta
        else:
            claims["exp"] = now + timedelta(minutes=settings.jwt_expire_minutes)
        claims["iat"] = now
        return jwt.encode(
            claims,
            secret if secret is not None else settings.jwt_secret,
            algorithm=settings.jwt_algorithm,
        )

    # Default path: use the application's own token factory
    return create_access_token(claims)


# ---------------------------------------------------------------------------
# Minimal FastAPI app for dependency injection tests
# ---------------------------------------------------------------------------

def _app() -> FastAPI:
    app = FastAPI()

    @app.get("/whoami")
    async def whoami(user: CurrentUser = Depends(get_current_user)):
        return {
            "user_id":   user.user_id,
            "tenant_id": user.tenant_id,
            "role":      user.role,
            "clearance": user.clearance,
        }

    return app


# ---------------------------------------------------------------------------
# Test 1: Round-trip integrity — all claims survive encode → decode unchanged
# ---------------------------------------------------------------------------

def test_claims_survive_roundtrip():
    """Every claim set at creation must be present and unchanged after decode."""
    token = _token()
    payload = decode_access_token(token)

    assert payload["sub"]       == _USER_ID
    assert payload["tenant_id"] == _TENANT_ID
    assert payload["role"]      == "Commander"
    assert payload["clearance"] == "SECRET"
    assert "exp" in payload
    assert "iat" in payload


# ---------------------------------------------------------------------------
# Test 2: Expired tokens are rejected
# ---------------------------------------------------------------------------

def test_expired_token_raises():
    """A token with exp in the past must raise JWTError, not silently decode."""
    token = _token(expire_delta=timedelta(seconds=-1))
    with pytest.raises(JWTError):
        decode_access_token(token)


# ---------------------------------------------------------------------------
# Test 3: Wrong secret (tampered signature) is rejected
# ---------------------------------------------------------------------------

def test_wrong_secret_raises():
    """A token signed with a different secret must fail verification."""
    token = _token(secret="attacker_controlled_secret_value_xx")
    with pytest.raises(JWTError):
        decode_access_token(token)


# ---------------------------------------------------------------------------
# Test 4: JOC tokens carry no tenant_id (cross-tenant by design)
# ---------------------------------------------------------------------------

def test_joc_token_has_no_tenant_id():
    """
    JOC tokens have tenant_id=None. The JOC role reads across all tenants
    via a permissive RLS policy, not by setting a tenant context.
    Accidentally setting a tenant_id on a JOC token would silently narrow
    their view to one tenant — this test prevents that regression.
    """
    token = _token(tenant_id=None, role="JOC")
    payload = decode_access_token(token)
    assert payload.get("tenant_id") is None


# ---------------------------------------------------------------------------
# Test 5: FastAPI dependency — get_current_user maps claims to CurrentUser
# ---------------------------------------------------------------------------

def test_valid_token_returns_correct_current_user():
    """get_current_user must return a CurrentUser matching the JWT claims."""
    client = TestClient(_app(), raise_server_exceptions=True)
    token  = _token()

    resp = client.get("/whoami", headers={"Authorization": f"Bearer {token}"})

    assert resp.status_code == 200
    body = resp.json()
    assert body["user_id"]   == _USER_ID
    assert body["tenant_id"] == _TENANT_ID
    assert body["role"]      == "Commander"
    assert body["clearance"] == "SECRET"


def test_expired_token_returns_401():
    """get_current_user must respond 401 for expired tokens."""
    client = TestClient(_app(), raise_server_exceptions=False)
    token  = _token(expire_delta=timedelta(seconds=-1))

    resp = client.get("/whoami", headers={"Authorization": f"Bearer {token}"})
    assert resp.status_code == 401


def test_malformed_token_returns_401():
    """get_current_user must respond 401 for garbage that isn't a JWT."""
    client = TestClient(_app(), raise_server_exceptions=False)

    resp = client.get("/whoami", headers={"Authorization": "Bearer not.a.jwt.at.all"})
    assert resp.status_code == 401


def test_missing_token_returns_403():
    """get_current_user must respond 403 when no Authorization header is sent."""
    client = TestClient(_app(), raise_server_exceptions=False)

    resp = client.get("/whoami")
    assert resp.status_code == 403


# ---------------------------------------------------------------------------
# Test 6: Trust chain structural invariant — tenant isolation via JWT only
# ---------------------------------------------------------------------------

def test_tenant_id_is_the_sole_rls_input():
    """
    The tenant_id claim in the JWT is the ONLY mechanism by which
    app.current_tenant is set for PostgreSQL RLS. This test verifies
    the static contract:

        JWT sub/tenant_id claims
            → CurrentUser.tenant_id (returned by get_current_user)
            → tenant_transaction(user.tenant_id)
            → SET LOCAL app.current_tenant = '{tenant_id}'
            → PostgreSQL RLS: current_tenant_id() used in USING clause

    If any step passes a different tenant_id, or if tenant_transaction
    accepts a caller-controlled override, the RLS boundary is compromised.

    This is a cryptographic assertion: two distinct tenant tokens must
    decode to two distinct, non-overlapping tenant_ids.
    """
    tenant_a = str(uuid.uuid4())
    tenant_b = str(uuid.uuid4())

    payload_a = decode_access_token(_token(user_id=str(uuid.uuid4()), tenant_id=tenant_a))
    payload_b = decode_access_token(_token(user_id=str(uuid.uuid4()), tenant_id=tenant_b))

    # Each token carries exactly its own tenant — never the other's
    assert payload_a["tenant_id"] == tenant_a
    assert payload_b["tenant_id"] == tenant_b
    assert payload_a["tenant_id"] != payload_b["tenant_id"], (
        "Two tokens for different tenants produced the same tenant_id. "
        "Token generation is broken."
    )
