-- SENTINEL — Migration 000006: Assets
-- Denormalized last_position/last_seen_at for fast map queries.
-- Updated by trigger on asset_positions INSERT (see migration 000007).

CREATE TABLE assets (
    id                  uuid                PRIMARY KEY DEFAULT uuid_generate_v4(),
    tenant_id           uuid                NOT NULL REFERENCES tenants(id),
    name                text                NOT NULL,
    callsign            text,
    asset_type          asset_type          NOT NULL,
    source              asset_source        NOT NULL DEFAULT 'manual',
    classification      classification_level NOT NULL DEFAULT 'UNCLASSIFIED',
    is_active           boolean             NOT NULL DEFAULT true,
    -- Denormalized current state (updated by trigger on asset_positions INSERT)
    last_position       geometry(Point, 4326),
    last_seen_at        timestamptz,
    last_speed_knots    double precision,
    last_heading_deg    double precision,
    --
    created_at          timestamptz         NOT NULL DEFAULT now(),
    updated_at          timestamptz         NOT NULL DEFAULT now(),
    metadata            jsonb               NOT NULL DEFAULT '{}'
);

CREATE INDEX assets_tenant_idx       ON assets (tenant_id);
CREATE INDEX assets_type_tenant_idx  ON assets (asset_type, tenant_id);
CREATE INDEX assets_source_idx       ON assets (source);
CREATE INDEX assets_position_idx     ON assets USING GIST (last_position)
    WHERE last_position IS NOT NULL;

ALTER TABLE assets ENABLE ROW LEVEL SECURITY;

CREATE POLICY assets_tenant_isolation ON assets
    AS RESTRICTIVE
    USING (tenant_id = current_tenant_id());

GRANT SELECT, INSERT, UPDATE ON assets TO sentinel_api;
GRANT SELECT ON assets TO sentinel_joc, sentinel_worker;
GRANT SELECT, UPDATE ON assets TO sentinel_daemon;  -- Daemon updates denormalized fields via trigger

CREATE TRIGGER assets_updated_at
    BEFORE UPDATE ON assets
    FOR EACH ROW EXECUTE FUNCTION moddatetime(updated_at);
