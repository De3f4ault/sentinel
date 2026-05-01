-- SENTINEL — Migration 000013: Procrastinate
-- Procrastinate task queue schema.
-- Procrastinate manages this schema itself via its own migration mechanism.
-- This migration installs the Procrastinate extension and creates the schema.
-- Run AFTER all SENTINEL tables are created.

-- Install Procrastinate's schema (managed by Procrastinate itself)
-- In practice, run: python -m procrastinate schema --apply
-- This migration file documents the dependency, not the exact schema.

-- Application-level task configuration is in workers/sentinel_workers/app.py.

COMMENT ON SCHEMA public IS
    'Procrastinate task queue tables (procrastinate_jobs, procrastinate_events, '
    'procrastinate_periodic_defers) are created by running: '
    '  cd workers && python -m procrastinate --app=sentinel_workers.app.app schema --apply '
    'This uses the same PostgreSQL database as SENTINEL, eliminating the need '
    'for a separate Redis or RabbitMQ broker.';
