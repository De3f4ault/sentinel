"""
Pytest configuration and shared fixtures for SENTINEL API tests.

Env vars are set here before any sentinel module is imported. pydantic-settings
reads from os.environ at class definition time — the order matters.
"""

import os

# Database — override in CI via SENTINEL_DATABASE_URL env var
os.environ.setdefault(
    "SENTINEL_DATABASE_URL",
    "postgres://sentinel_api:sentinel_dev_api@localhost:5434/sentinel",
)
os.environ.setdefault(
    "SENTINEL_DATABASE_URL_LISTENER",
    "postgres://sentinel_worker:sentinel_dev_worker@localhost:5434/sentinel",
)

# JWT — must match what CI injects via SENTINEL_JWT_SECRET
os.environ.setdefault("SENTINEL_JWT_SECRET",         "test_jwt_secret_for_ci_at_least_32_chars")
os.environ.setdefault("SENTINEL_JWT_ALGORITHM",      "HS256")
os.environ.setdefault("SENTINEL_JWT_EXPIRE_MINUTES", "60")
