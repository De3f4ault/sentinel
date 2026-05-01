-- SENTINEL — Migration 000001: Extensions
-- Extensions required by all subsequent migrations.
-- Must be installed before any table, function, or type is created.

CREATE EXTENSION IF NOT EXISTS postgis;
CREATE EXTENSION IF NOT EXISTS postgis_raster;    -- Elevation raster storage
CREATE EXTENSION IF NOT EXISTS pgrouting;          -- Terrain-aware route planning
CREATE EXTENSION IF NOT EXISTS pgcrypto;           -- sha256() for audit hash chain
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";        -- uuid_generate_v4()
CREATE EXTENSION IF NOT EXISTS pg_trgm;            -- Fuzzy text search on asset names
