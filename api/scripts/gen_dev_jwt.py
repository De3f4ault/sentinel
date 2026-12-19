#!/usr/bin/env python3
"""
Generate a long-lived dev JWT for the CDR Alpha user.

Usage (from project root):
    docker exec sentinel-api python3 /app/scripts/gen_dev_jwt.py

Output: JWT string. Copy into frontend/.env as VITE_DEV_JWT.

The token encodes:
    sub:       a1000000-0000-0000-0000-000000000001  (CDR Alpha)
    tenant_id: a0000000-0000-0000-0000-000000000001  (ALPHA Coalition)
    role:      Commander
    clearance: SECRET
    exp:       1 year from generation

SECURITY: For development use only. Never use in production.
"""

import os
import sys

sys.path.insert(0, "/app")

# Override expiry to 1 year before loading settings
os.environ["SENTINEL_JWT_EXPIRE_MINUTES"] = "525600"

import importlib
import sentinel.config as cfg
importlib.reload(cfg)

from sentinel.auth.jwt import create_access_token

token = create_access_token({
    "sub":       "a1000000-0000-0000-0000-000000000001",
    "tenant_id": "a0000000-0000-0000-0000-000000000001",
    "role":      "Commander",
    "clearance": "SECRET",
})

print(f"\nVITE_DEV_JWT={token}\n")
print("Copy the line above into frontend/.env")
