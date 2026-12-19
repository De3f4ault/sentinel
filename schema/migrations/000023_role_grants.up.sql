-- SENTINEL — Migration 000023: Role Grants for Phase 1
-- Fixes two runtime issues in the Python layer.

-- 1. joc_transaction() needs SET LOCAL ROLE sentinel_joc inside a transaction.
--    This requires sentinel_api to be a member of sentinel_joc.
--
--    CRITICAL: WITH INHERIT FALSE — sentinel_api must NOT inherit sentinel_joc's
--    privileges and RLS policies passively. Without this, sentinel_api inherits
--    the JOC permissive USING(true) policy on every table, which bypasses all
--    tenant isolation — every sentinel_api query sees all tenants' data.
--
--    WITH INHERIT FALSE means: sentinel_api can explicitly SET LOCAL ROLE sentinel_joc
--    within a transaction to perform JOC queries, but cannot passively use JOC's
--    policies while connected as sentinel_api.
GRANT sentinel_joc TO sentinel_api WITH INHERIT FALSE;

-- 2. The NOTIFY listener runs inside the API process but needs to read and
--    acknowledge breach_events across ALL tenants.
--    sentinel_worker has BYPASSRLS so RLS is not a concern.
GRANT SELECT, UPDATE ON breach_events TO sentinel_worker;
