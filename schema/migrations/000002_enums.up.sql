-- SENTINEL — Migration 000002: All Enum Types
-- Consolidated in one migration so every subsequent table can reference them.

CREATE TYPE classification_level AS ENUM ('UNCLASSIFIED', 'CONFIDENTIAL', 'SECRET');

CREATE TYPE sentinel_role AS ENUM ('Commander', 'Analyst', 'Operator', 'Observer', 'JOC');

CREATE TYPE asset_type AS ENUM ('vehicle', 'personnel', 'uav', 'naval', 'aircraft');

CREATE TYPE asset_source AS ENUM ('gps_daemon', 'adsb', 'manual');

CREATE TYPE geofence_type AS ENUM ('exclusion', 'inclusion', 'observation', 'forward_ob', 'no_fly');

CREATE TYPE route_status AS ENUM ('planned', 'active', 'completed', 'invalidated', 'aborted');

CREATE TYPE threat_source AS ENUM ('acled', 'gtd', 'unosat', 'manual');

CREATE TYPE threat_severity AS ENUM ('low', 'medium', 'high', 'critical');

CREATE TYPE import_batch_status AS ENUM ('importing', 'imported', 'invalidated', 'failed');

CREATE TYPE operation_status AS ENUM ('planning', 'active', 'completed', 'cancelled');

CREATE TYPE decision_type AS ENUM (
    'route_order', 'asset_tasking', 'zone_activation', 'zone_deactivation',
    'breach_acknowledgement', 'threat_assessment', 'manual_threat_entry',
    'asset_reassignment', 'operation_status_change'
);
