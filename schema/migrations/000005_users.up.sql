-- SENTINEL — Migration 000005: Users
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
    updated_at      timestamptz             NOT NULL DEFAULT now(),
    metadata        jsonb                   NOT NULL DEFAULT '{}'
);

-- UNIQUE on email already creates a B-tree index — no separate email index needed.
CREATE INDEX users_tenant_idx ON users (tenant_id) WHERE tenant_id IS NOT NULL;
CREATE INDEX users_role_idx   ON users (role);

-- Auto-set updated_at on every UPDATE
CREATE TRIGGER users_updated_at
    BEFORE UPDATE ON users
    FOR EACH ROW EXECUTE FUNCTION moddatetime(updated_at);

-- RLS
ALTER TABLE users ENABLE ROW LEVEL SECURITY;

CREATE POLICY users_tenant_isolation ON users
    AS RESTRICTIVE
    USING (tenant_id = current_tenant_id());

GRANT SELECT, INSERT, UPDATE ON users TO sentinel_api;
GRANT SELECT ON users TO sentinel_joc, sentinel_worker;

-- ---------------------------------------------------------------------------
-- Authentication lookup — SECURITY DEFINER bypasses RLS
-- ---------------------------------------------------------------------------
-- The login endpoint cannot set app.current_tenant before knowing who the
-- user is. This function runs with the privileges of the defining role
-- (sentinel_migration / superuser), so RLS does not apply.
-- The application layer verifies the password_hash using passlib.

CREATE OR REPLACE FUNCTION lookup_user_by_email(p_email text)
RETURNS TABLE(
    user_id         uuid,
    tenant_id       uuid,
    role            sentinel_role,
    clearance       classification_level,
    display_name    text,
    password_hash   text,
    is_active       boolean
) AS $$
    SELECT id, tenant_id, role, clearance, display_name, password_hash, is_active
    FROM users
    WHERE email = p_email;
$$ LANGUAGE sql STABLE SECURITY DEFINER;

-- Only the API role can call this function
REVOKE EXECUTE ON FUNCTION lookup_user_by_email(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION lookup_user_by_email(text) TO sentinel_api;

COMMENT ON FUNCTION lookup_user_by_email(text) IS
    'Bypasses RLS to look up a user by email during login. '
    'Returns the password_hash for application-layer verification. '
    'SECURITY DEFINER — executes with superuser privileges. '
    'Only callable by sentinel_api role.';
