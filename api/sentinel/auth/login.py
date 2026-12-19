"""
Authentication endpoint — POST /auth/login

Calls the lookup_user_by_email() SECURITY DEFINER function to bypass RLS,
verifies the password hash with passlib/bcrypt, and returns a signed JWT.

The JWT claims become the source of truth for tenant_id, role, and clearance
in all subsequent API calls. See auth/jwt.py for the trust chain.
"""

import bcrypt as bcrypt_lib
from fastapi import APIRouter, HTTPException, status
from pydantic import BaseModel

from sentinel.auth.jwt import create_access_token
from sentinel.db.connection import system_transaction

router = APIRouter(prefix="/auth", tags=["Authentication"])


class LoginRequest(BaseModel):
    email: str
    password: str


class LoginResponse(BaseModel):
    access_token: str
    token_type: str = "bearer"
    user_id: str
    tenant_id: str | None
    role: str
    display_name: str


@router.post("/login", response_model=LoginResponse)
async def login(body: LoginRequest):
    """
    Authenticate a user and return a JWT.

    The login flow:
        1. lookup_user_by_email() — SECURITY DEFINER, bypasses RLS
        2. Verify password hash with bcrypt
        3. Return signed JWT with {sub, tenant_id, role, clearance}

    Errors:
        401 — Invalid email or password (same message for both — no user enumeration)
        403 — Account is disabled
    """
    async with system_transaction() as conn:
        row = await conn.fetchrow(
            "SELECT * FROM lookup_user_by_email($1)",
            body.email,
        )

    if row is None:
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Invalid credentials",
        )

    if not row["is_active"]:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Account disabled",
        )

    if not bcrypt_lib.checkpw(
        body.password.encode(),
        row["password_hash"].encode(),
    ):
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Invalid credentials",
        )

    # Update last_login_at
    async with system_transaction() as conn:
        await conn.execute(
            "UPDATE users SET last_login_at = now() WHERE id = $1",
            row["user_id"],
        )

    token = create_access_token({
        "sub": str(row["user_id"]),
        "tenant_id": str(row["tenant_id"]) if row["tenant_id"] else None,
        "role": row["role"],
        "clearance": row["clearance"],
    })

    return LoginResponse(
        access_token=token,
        user_id=str(row["user_id"]),
        tenant_id=str(row["tenant_id"]) if row["tenant_id"] else None,
        role=row["role"],
        display_name=row["display_name"],
    )
