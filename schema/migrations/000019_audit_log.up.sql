-- SENTINEL — Migration 000019: Audit Log
-- Hash-chained, append-only, tamper-evident.

CREATE TABLE audit_log (
    id              bigserial       PRIMARY KEY,
    tenant_id       uuid,
    user_id         uuid,
    role            sentinel_role,
    action          text            NOT NULL,
    table_name      text,
    row_id          text,
    old_data        jsonb,
    new_data        jsonb,
    classification  classification_level,
    ip_address      inet,
    recorded_at     timestamptz     NOT NULL DEFAULT now(),
    prev_hash       bytea           NOT NULL,
    this_hash       bytea           NOT NULL
);

CREATE INDEX audit_log_recorded_at_idx ON audit_log (recorded_at DESC);
CREATE INDEX audit_log_tenant_idx      ON audit_log (tenant_id, recorded_at DESC) WHERE tenant_id IS NOT NULL;
CREATE INDEX audit_log_user_idx        ON audit_log (user_id, recorded_at DESC) WHERE user_id IS NOT NULL;

GRANT INSERT ON audit_log TO sentinel_api, sentinel_daemon, sentinel_worker;
GRANT SELECT ON audit_log TO sentinel_joc;
GRANT USAGE ON SEQUENCE audit_log_id_seq TO sentinel_api, sentinel_daemon, sentinel_worker;

-- Hash chain trigger
CREATE OR REPLACE FUNCTION audit_log_hash_chain() RETURNS trigger AS $$
DECLARE
    last_hash   bytea;
    row_data    text;
    genesis     bytea := '\x0000000000000000000000000000000000000000000000000000000000000000'::bytea;
BEGIN
    SELECT this_hash INTO last_hash FROM audit_log ORDER BY id DESC LIMIT 1;
    IF last_hash IS NULL THEN last_hash := genesis; END IF;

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
    BEFORE INSERT ON audit_log FOR EACH ROW EXECUTE FUNCTION audit_log_hash_chain();

-- Append-only enforcement
CREATE RULE audit_log_no_update AS ON UPDATE TO audit_log DO INSTEAD NOTHING;
CREATE RULE audit_log_no_delete AS ON DELETE TO audit_log DO INSTEAD NOTHING;
