DROP RULE IF EXISTS audit_log_no_delete ON audit_log;
DROP RULE IF EXISTS audit_log_no_update ON audit_log;
DROP TRIGGER IF EXISTS audit_log_before_insert ON audit_log;
DROP FUNCTION IF EXISTS audit_log_hash_chain();
DROP TABLE IF EXISTS audit_log CASCADE;
