DROP FUNCTION IF EXISTS current_sentinel_user_id() CASCADE;
DROP FUNCTION IF EXISTS current_tenant_id() CASCADE;
-- Roles are not dropped — they may own objects in other databases.
