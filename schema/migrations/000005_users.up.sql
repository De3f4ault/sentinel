-- SENTINEL — Migration 000005: Users
-- The missing table that blocks Phase 1.
-- Maps JWT sub claims to tenants, roles, and clearance levels.

CREATE TABLE users (
    id              uuid                    PRIMARY KEY DEFAULT uuid_generate_v4(),
    tenant_id       uuid                    REFERENCES tenants(id),  -- NULL for JOC users
    email           text                    NOT NULL UNIQUE,
    display_name    text                    NOT NULL,
    role            sentinel_role           NOT NULL DEFAULT 'Observer',
    clearance       classification_level    NOT NULL DEFAULT 'UNCLASSIFIED',
    password_hash   text                    NOT NULL,
    is_active       boolean                 NOT NULL DEFAULT true,
    last_login_at   timestamptz,
    created_at      timestamptz             NOT NULL DEFAULT now(),
    metadata        jsonb                   NOT NULL DEFAULT '{}'
);

CREATE INDEX users_tenant_idx ON users (tenant_id) WHERE tenant_id IS NOT NULL;
CREATE INDEX users_email_idx  ON users (email);
CREATE INDEX users_role_idx   ON users (role);

-- RLS: tenant users see only their own tenant's users. JOC users (tenant_id IS NULL)
-- are not visible to tenant queries — they use joc_transaction which bypasses RLS.
ALTER TABLE users ENABLE ROW LEVEL SECURITY;

CREATE POLICY users_tenant_isolation ON users
    AS RESTRICTIVE
    USING (tenant_id = current_tenant_id());

GRANT SELECT, INSERT, UPDATE ON users TO sentinel_api;
GRANT SELECT ON users TO sentinel_joc, sentinel_worker;

COMMENT ON COLUMN users.tenant_id IS
    'NULL for JOC users — they do not belong to a single tenant. '
    'JOC users authenticate via the same JWT flow but use joc_transaction() '
    'which does not set app.current_tenant.';
