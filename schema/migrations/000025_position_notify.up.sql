-- SENTINEL — Migration 000025: Position Channel NOTIFY Trigger
--
-- Fires pg_notify('position_channel', '') on every INSERT into asset_positions.
-- Empty payload — same pattern as breach_events_notify_trigger.
-- Listener reads asset_positions WHERE recorded_at > last_seen after waking.
-- This prevents NOTIFY payload size limits from becoming a problem at high
-- asset update frequency (100+ assets reporting at 1Hz).
--
-- The existing asset_positions_update_last trigger (denormalize to assets)
-- is separate and fires independently — execution order within the same
-- FOR EACH ROW is deterministic (denormalize fires first, registered first).

CREATE OR REPLACE FUNCTION asset_positions_notify_trigger()
RETURNS trigger AS $$
BEGIN
    PERFORM pg_notify('position_channel', '');
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER asset_positions_after_insert
    AFTER INSERT ON asset_positions
    FOR EACH ROW
    EXECUTE FUNCTION asset_positions_notify_trigger();
