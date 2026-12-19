-- SENTINEL — Seed: Test Users
-- One commander per tenant + one JOC user.
-- Passwords are bcrypt hashes of 'sentinel_dev' — never use in production.

INSERT INTO users (id, tenant_id, email, display_name, role, clearance, password_hash) VALUES
-- ALPHA commander
(
    'a1000000-0000-0000-0000-000000000001',
    'a0000000-0000-0000-0000-000000000001',
    'commander@alpha.sentinel.local',
    'CDR Alpha',
    'Commander',
    'SECRET',
    '$2b$12$BMLQlQ8coQHjI1F1rP0BCeMSeH/7FJewLeHykMFmaxwANmp5uLsby'
),
-- ALPHA analyst
(
    'a1000000-0000-0000-0000-000000000002',
    'a0000000-0000-0000-0000-000000000001',
    'analyst@alpha.sentinel.local',
    'ANL Alpha',
    'Analyst',
    'CONFIDENTIAL',
    '$2b$12$BMLQlQ8coQHjI1F1rP0BCeMSeH/7FJewLeHykMFmaxwANmp5uLsby'
),
-- BRAVO commander
(
    'a1000000-0000-0000-0000-000000000003',
    'b0000000-0000-0000-0000-000000000002',
    'commander@bravo.sentinel.local',
    'CDR Bravo',
    'Commander',
    'CONFIDENTIAL',
    '$2b$12$BMLQlQ8coQHjI1F1rP0BCeMSeH/7FJewLeHykMFmaxwANmp5uLsby'
),
-- JOC — no tenant (cross-tenant read)
(
    'a1000000-0000-0000-0000-000000000099',
    NULL,
    'joc@sentinel.local',
    'Joint Ops Commander',
    'JOC',
    'SECRET',
    '$2b$12$BMLQlQ8coQHjI1F1rP0BCeMSeH/7FJewLeHykMFmaxwANmp5uLsby'
);
