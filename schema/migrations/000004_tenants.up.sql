-- SENTINEL — Migration 000004: Tenants
-- Fixed: uses classification_level enum. Added theatre_bbox, colour, metadata.

CREATE TABLE tenants (
    id                      uuid                PRIMARY KEY DEFAULT uuid_generate_v4(),
    name                    text                NOT NULL,
    code                    text                NOT NULL UNIQUE,
    classification_ceiling  classification_level NOT NULL DEFAULT 'UNCLASSIFIED',
    theatre_bbox            geometry(Polygon, 4326),  -- Area of operations bounding box
    colour                  text                NOT NULL DEFAULT '#3B82F6',  -- Hex colour for JOC map
    is_active               boolean             NOT NULL DEFAULT true,
    created_at              timestamptz         NOT NULL DEFAULT now(),
    metadata                jsonb               NOT NULL DEFAULT '{}'
);

GRANT SELECT ON tenants TO sentinel_api, sentinel_joc, sentinel_worker;
GRANT INSERT, UPDATE ON tenants TO sentinel_api;
