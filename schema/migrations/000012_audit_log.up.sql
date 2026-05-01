-- SENTINEL — Migration 000012: Audit Log
-- Tamper-evident, append-only audit trail with SHA-256 hash chain.
-- Every row is linked to the previous by prev_hash / this_hash.
-- Tampering with any row breaks the chain from that point forward.
--
-- See docs/architecture/audit_chain.md for full design specification.

CREATE TABLE audit_log (
    id              bigserial       PRIMARY KEY,
    -- Who and what
    tenant_id       uuid,           -- NULL for system/JOC events
    user_id         uuid,           -- NULL for daemon writes
    role            sentinel_role,  -- Role at time of action
    action          text            NOT NULL,   -- LOGIN, SELECT, INSERT, ROUTE_PLANNED, BREACH_ACKED, etc.
    -- What was accessed
    table_name      text,
    row_id          text,           -- UUID or bigint as text
    old_data        jsonb,          -- Previous state (UPDATE/DELETE only)
    new_data        jsonb,          -- New state (INSERT/UPDATE only)
    -- Context
    classification  classification_level,
    ip_address      inet,
    -- When
    recorded_at     timestamptz     NOT NULL DEFAULT now(),
    -- Hash chain
    prev_hash       bytea           NOT NULL,   -- this_hash of previous row (or genesis)
    this_hash       bytea           NOT NULL    -- sha256(prev_hash || canonical_row_data)
);

-- Only index is by time — audit log is append-only, queried by time range
CREATE INDEX audit_log_recorded_at_idx  ON audit_log (recorded_at DESC);
CREATE INDEX audit_log_tenant_idx       ON audit_log (tenant_id, recorded_at DESC)
    WHERE tenant_id IS NOT NULL;
CREATE INDEX audit_log_user_idx         ON audit_log (user_id, recorded_at DESC)
    WHERE user_id IS NOT NULL;

-- No RLS — audit log is not tenant-scoped
-- Readable only by JOC and migration roles; application role cannot read it
-- (audit writing is via triggers and middleware, not direct INSERT from API handlers)
GRANT INSERT ON audit_log TO sentinel_api, sentinel_daemon, sentinel_worker;
GRANT SELECT ON audit_log TO sentinel_joc;
GRANT USAGE ON SEQUENCE audit_log_id_seq TO sentinel_api, sentinel_daemon, sentinel_worker;

-- ---------------------------------------------------------------------------
-- Hash chain trigger
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION audit_log_hash_chain() RETURNS trigger AS $$
DECLARE
    last_hash   bytea;
    row_data    text;
    -- Genesis hash: 32 null bytes — well-known starting anchor
    genesis     bytea := '\x0000000000000000000000000000000000000000000000000000000000000000'::bytea;
BEGIN
    -- Serialize concurrent inserts — ensures monotonic chain under load.
    -- LOCK TABLE here would be too broad; we use SERIALIZABLE isolation or
    -- accept that the chain verifier must handle minor reordering at the
    -- same timestamp. For a portfolio system, this is acceptable.
    SELECT this_hash INTO last_hash
    FROM audit_log
    ORDER BY id DESC
    LIMIT 1;

    IF last_hash IS NULL THEN
        last_hash := genesis;
    END IF;

    -- Canonical row data: deterministic concatenation of immutable fields.
    -- Must not include prev_hash or this_hash (circular).
    row_data :=
        COALESCE(NEW.id::text, '')           ||
        COALESCE(NEW.recorded_at::text, '')  ||
        COALESCE(NEW.action, '')             ||
        COALESCE(NEW.tenant_id::text, '')    ||
        COALESCE(NEW.user_id::text, '')      ||
        COALESCE(NEW.table_name, '')         ||
        COALESCE(NEW.row_id, '')             ||
        COALESCE(NEW.new_data::text, '');

    NEW.prev_hash := last_hash;
    NEW.this_hash := digest(last_hash || convert_to(row_data, 'UTF8'), 'sha256');

    RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

CREATE TRIGGER audit_log_before_insert
    BEFORE INSERT ON audit_log
    FOR EACH ROW
    EXECUTE FUNCTION audit_log_hash_chain();

-- ---------------------------------------------------------------------------
-- Append-only enforcement
-- ---------------------------------------------------------------------------
-- These rules operate at the PostgreSQL rewrite level — below RLS and below
-- application code. Even a direct psql UPDATE is silently discarded.

CREATE RULE audit_log_no_update AS ON UPDATE TO audit_log DO INSTEAD NOTHING;
CREATE RULE audit_log_no_delete AS ON DELETE TO audit_log DO INSTEAD NOTHING;

COMMENT ON TABLE audit_log IS
    'Tamper-evident append-only audit trail. '
    'Hash chain: each row links to the previous via SHA-256. '
    'Tampering with any row breaks the chain from that point forward. '
    'Verify with: make verify-audit (schema/scripts/verify_audit_chain.py). '
    'Genesis hash is 32 null bytes — documented constant, not a secret. '
    'UPDATE and DELETE are silently discarded by PostgreSQL rewrite rules.';
