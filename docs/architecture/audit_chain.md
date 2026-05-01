# SENTINEL — Audit Chain

> The audit log is tamper-evident by construction.
> Defined in migration 000012. Implemented in PostgreSQL triggers.
> No application code participates in hash computation.

---

## Design

Each row in `audit_log` contains:

| Column | Description |
|---|---|
| `id` | Sequential bigint — monotonically increasing |
| `recorded_at` | Timestamp — when the event was recorded |
| `tenant_id` | NULL for system events (worker tasks, JOC queries) |
| `user_id` | Who performed the action |
| `action` | What happened (`SELECT`, `INSERT`, `UPDATE`, `DELETE`, `LOGIN`, `ROUTE_PLANNED`, etc.) |
| `table_name` | Which table was affected (NULL for non-data events) |
| `row_id` | Which row was affected |
| `old_data` | Previous state (JSONB, for UPDATE/DELETE) |
| `new_data` | New state (JSONB, for INSERT/UPDATE) |
| `classification` | Classification level of the accessed data |
| `prev_hash` | `this_hash` of the immediately preceding row |
| `this_hash` | `sha256(prev_hash || id || recorded_at || action || tenant_id || new_data)` |

---

## The Hash Chain

```
Row 1:  prev_hash = GENESIS_HASH (well-known constant)
        this_hash = sha256(GENESIS_HASH || "1" || "2024-01-01..." || "LOGIN" || ...)

Row 2:  prev_hash = Row 1's this_hash
        this_hash = sha256(Row 1's this_hash || "2" || "2024-01-01..." || "SELECT" || ...)

Row N:  prev_hash = Row (N-1)'s this_hash
        this_hash = sha256(Row (N-1)'s this_hash || ...)
```

Tampering with any row breaks the hash of that row — its `this_hash` no longer matches `sha256(prev_hash || row_data)`. All subsequent rows inherit a broken `prev_hash`. The break point and everything after it is detectable.

**Genesis hash:** `\x00` × 32 (32 null bytes). A well-known constant defined in `000012_audit_log.up.sql`. Not secret — its purpose is to anchor the chain, not to be a cryptographic secret.

---

## PostgreSQL Implementation

The hash is computed by a trigger — not by application code. Application code cannot bypass the hash computation by writing directly to `audit_log`.

```sql
-- Simplified — see migration 000012 for full implementation
CREATE OR REPLACE FUNCTION audit_log_hash_chain() RETURNS trigger AS $$
DECLARE
    last_hash bytea;
    row_data  text;
BEGIN
    -- Get the hash of the last row
    SELECT this_hash INTO last_hash
    FROM audit_log
    ORDER BY id DESC
    LIMIT 1
    FOR UPDATE;  -- Serialize concurrent inserts

    IF last_hash IS NULL THEN
        last_hash := '\x0000000000000000000000000000000000000000000000000000000000000000'::bytea;
    END IF;

    -- Canonical row data for hashing
    row_data := coalesce(NEW.id::text, '') ||
                coalesce(NEW.recorded_at::text, '') ||
                coalesce(NEW.action, '') ||
                coalesce(NEW.tenant_id::text, '') ||
                coalesce(NEW.user_id::text, '') ||
                coalesce(NEW.new_data::text, '');

    NEW.prev_hash := last_hash;
    NEW.this_hash := digest(last_hash || row_data::bytea, 'sha256');

    RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;
```

---

## Append-Only Enforcement

```sql
-- No UPDATE on audit_log — ever
CREATE RULE audit_log_no_update AS ON UPDATE TO audit_log DO INSTEAD NOTHING;

-- No DELETE on audit_log — ever
CREATE RULE audit_log_no_delete AS ON DELETE TO audit_log DO INSTEAD NOTHING;
```

These rules operate at the PostgreSQL rewrite level — below application code and below RLS. Even a superuser `UPDATE` is silently discarded. Deletion of classified records is handled via a `deleted_flag` and a classification retention procedure, not physical deletion.

---

## Chain Verification

`make verify-audit` runs `schema/scripts/verify_audit_chain.py`:

```
Walk audit_log in id order.
For each row:
    Compute expected_hash = sha256(prev_hash || row_data)
    Compare expected_hash to stored this_hash
    If mismatch: report row id, timestamp, and action — chain is broken here
If no mismatch: report "Audit chain intact — N rows verified"
```

This script runs:
- On demand via `make verify-audit`
- Weekly via `.github/workflows/audit-verify.yml`
- Optionally as a scheduled Procrastinate task in production

A broken chain that goes undetected is not tamper-evidence. Detection must be scheduled.

---

## Chain Custody and Data Provenance

In addition to the hash chain, SENTINEL tracks data provenance:

Every `threat_events` row carries:
- `source` — which dataset (`acled`, `gtd`, `unosat`)
- `import_batch_id` — which `threat_import_batches` row produced it
- `source_id` — the original record identifier in the source dataset
- `source_hash` — sha256 of the raw source record

This means any threat zone can be traced back to a specific import event, a specific source file, and a specific record in that file. Intelligence has provenance. This is not optional for a system that reasons from threat data.
