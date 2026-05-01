#!/usr/bin/env python3
"""
SENTINEL Audit Log Hash Chain Verifier

Walks the audit_log table in id order, recomputes each row's hash,
and reports the first broken link.

Exit code 0: chain is intact.
Exit code 1: chain is broken — reports break point.
Exit code 2: configuration error.

Usage:
    python schema/scripts/verify_audit_chain.py
    SENTINEL_DATABASE_URL=postgres://... python schema/scripts/verify_audit_chain.py

Scheduled by: .github/workflows/audit-verify.yml (weekly)
Manual run: make verify-audit
"""

import asyncio
import hashlib
import os
import sys


async def verify_chain() -> int:
    try:
        import asyncpg
    except ImportError:
        print("ERROR: asyncpg not installed. Run: pip install asyncpg", file=sys.stderr)
        return 2

    database_url = os.environ.get("SENTINEL_DATABASE_URL")
    if not database_url:
        print("ERROR: SENTINEL_DATABASE_URL not set.", file=sys.stderr)
        return 2

    # Genesis hash — 32 null bytes. Defined in migration 000012.
    genesis_hash = bytes(32)

    try:
        conn = await asyncpg.connect(dsn=database_url)
    except Exception as exc:
        print(f"ERROR: Could not connect to database: {exc}", file=sys.stderr)
        return 2

    try:
        total = await conn.fetchval("SELECT COUNT(*) FROM audit_log")
        print(f"Verifying audit chain — {total} rows...")

        prev_hash = genesis_hash
        verified = 0
        batch_size = 1000

        async with conn.transaction():
            cursor = conn.cursor(
                "SELECT id, recorded_at, action, tenant_id, user_id, "
                "table_name, row_id, new_data, prev_hash, this_hash "
                "FROM audit_log ORDER BY id ASC",
                prefetch=batch_size,
            )

            async for row in cursor:
                row_id = row["id"]

                # Verify prev_hash linkage
                stored_prev = bytes(row["prev_hash"])
                if stored_prev != prev_hash:
                    print(
                        f"\nCHAIN BROKEN at row id={row_id}",
                        file=sys.stderr,
                    )
                    print(
                        f"  Expected prev_hash: {prev_hash.hex()}",
                        file=sys.stderr,
                    )
                    print(
                        f"  Stored  prev_hash: {stored_prev.hex()}",
                        file=sys.stderr,
                    )
                    print(
                        f"  Row action={row['action']!r} recorded_at={row['recorded_at']}",
                        file=sys.stderr,
                    )
                    return 1

                # Recompute this_hash using the same canonical concatenation as the trigger
                row_data = (
                    (str(row_id) if row_id else "") +
                    (str(row["recorded_at"]) if row["recorded_at"] else "") +
                    (row["action"] or "") +
                    (str(row["tenant_id"]) if row["tenant_id"] else "") +
                    (str(row["user_id"]) if row["user_id"] else "") +
                    (row["table_name"] or "") +
                    (row["row_id"] or "") +
                    (str(row["new_data"]) if row["new_data"] else "")
                )

                expected_hash = hashlib.sha256(
                    prev_hash + row_data.encode("utf-8")
                ).digest()

                stored_hash = bytes(row["this_hash"])
                if expected_hash != stored_hash:
                    print(
                        f"\nHASH MISMATCH at row id={row_id}",
                        file=sys.stderr,
                    )
                    print(
                        f"  Expected this_hash: {expected_hash.hex()}",
                        file=sys.stderr,
                    )
                    print(
                        f"  Stored  this_hash: {stored_hash.hex()}",
                        file=sys.stderr,
                    )
                    print(
                        f"  Row action={row['action']!r} recorded_at={row['recorded_at']}",
                        file=sys.stderr,
                    )
                    return 1

                prev_hash = stored_hash
                verified += 1

                if verified % 10000 == 0:
                    print(f"  ...{verified}/{total} rows verified")

    finally:
        await conn.close()

    print(f"\nAudit chain intact — {verified} rows verified. No breaks found.")
    return 0


if __name__ == "__main__":
    sys.exit(asyncio.run(verify_chain()))
