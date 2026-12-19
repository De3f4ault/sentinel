"""
JWT token creation, verification, and FastAPI dependency for extracting
the authenticated user from the Authorization header.

Trust chain:
    1. Login endpoint verifies credentials → creates JWT with claims
    2. Every subsequent request passes JWT in Authorization: Bearer header
    3. get_current_user() decodes and validates → returns CurrentUser
    4. Route handler passes CurrentUser.tenant_id to tenant_transaction()
    5. PostgreSQL RLS enforces isolation at the database boundary

The JWT is the ONLY source of tenant_id for RLS. If the JWT is compromised,
the security boundary is the PostgreSQL role + RLS policy, not this code.

See docs/architecture/trust_chain.md
"""

from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
from typing import Any

from fastapi import Depends, HTTPException, status
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer
from jose import JWTError, jwt

from sentinel.config import settings

_security = HTTPBearer()


def create_access_token(claims: dict[str, Any]) -> str:
    """
    Create a signed JWT with the given claims.

    Standard claims added automatically:
        exp — expiration time (from settings.jwt_expire_minutes)
        iat — issued at
    """
    to_encode = claims.copy()
    now = datetime.now(timezone.utc)
    to_encode.update({
        "exp": now + timedelta(minutes=settings.jwt_expire_minutes),
        "iat": now,
    })
    return jwt.encode(to_encode, settings.jwt_secret, algorithm=settings.jwt_algorithm)


def decode_access_token(token: str) -> dict[str, Any]:
    """Decode and validate a JWT. Raises JWTError on failure."""
    return jwt.decode(
        token,
        settings.jwt_secret,
        algorithms=[settings.jwt_algorithm],
    )


@dataclass(frozen=True, slots=True)
class CurrentUser:
    """Authenticated user extracted from a verified JWT."""
    user_id: str
    tenant_id: str | None  # None for JOC users
    role: str
    clearance: str


async def get_current_user(
    credentials: HTTPAuthorizationCredentials = Depends(_security),
) -> CurrentUser:
    """
    FastAPI dependency — extracts and validates the authenticated user.

    Usage in route handlers:
        @router.get("/assets")
        async def list_assets(user: CurrentUser = Depends(get_current_user)):
            async with tenant_transaction(user.tenant_id, user.user_id, user.clearance) as conn:
                ...
    """
    try:
        payload = decode_access_token(credentials.credentials)
    except JWTError:
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Invalid or expired token",
            headers={"WWW-Authenticate": "Bearer"},
        )

    return CurrentUser(
        user_id=payload["sub"],
        tenant_id=payload.get("tenant_id"),
        role=payload.get("role", "Observer"),
        clearance=payload.get("clearance", "UNCLASSIFIED"),
    )
