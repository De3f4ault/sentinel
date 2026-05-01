DROP TRIGGER IF EXISTS breach_events_after_insert ON breach_events;
DROP FUNCTION IF EXISTS breach_events_notify_trigger();
DROP TABLE IF EXISTS breach_events CASCADE;
