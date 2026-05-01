-- SENTINEL — Migration 000017: Threat Heatmaps
-- Nightly KDE heatmap output as PostGIS raster.

CREATE TABLE threat_heatmaps (
    id              serial          PRIMARY KEY,
    rast            raster          NOT NULL,
    generated_at    timestamptz     NOT NULL DEFAULT now(),
    valid_until     timestamptz,
    parameters      jsonb           NOT NULL DEFAULT '{}',  -- KDE bandwidth, cell size, etc.
    bbox            geometry(Polygon, 4326),
    is_current      boolean         NOT NULL DEFAULT true
);

CREATE INDEX threat_heatmaps_rast_idx    ON threat_heatmaps USING GIST (ST_ConvexHull(rast));
CREATE INDEX threat_heatmaps_current_idx ON threat_heatmaps (is_current) WHERE is_current = true;

GRANT SELECT ON threat_heatmaps TO sentinel_api, sentinel_joc, sentinel_worker;
GRANT INSERT, UPDATE ON threat_heatmaps TO sentinel_worker;
GRANT USAGE ON SEQUENCE threat_heatmaps_id_seq TO sentinel_worker;
