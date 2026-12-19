-- =============================================================================
-- Migration 000032 DOWN — live feed infrastructure rollback
-- =============================================================================
DROP INDEX  IF EXISTS asset_positions_dedup_window_idx;
DROP INDEX  IF EXISTS asset_positions_superseded_idx;
ALTER TABLE asset_positions DROP COLUMN IF EXISTS superseded_by;

DROP POLICY IF EXISTS asset_feed_identifiers_tenant_isolation ON asset_feed_identifiers;
DROP INDEX  IF EXISTS asset_feed_identifiers_type_active_idx;
DROP INDEX  IF EXISTS asset_feed_identifiers_asset_idx;
DROP TABLE  IF EXISTS asset_feed_identifiers CASCADE;
