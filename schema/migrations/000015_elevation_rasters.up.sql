-- SENTINEL — Migration 000015: Elevation Rasters
-- PostGIS raster table for SRTM 30m and Copernicus 10m DEM tiles.
-- Populated by schema/scripts/load_srtm.sh using raster2pgsql.

CREATE TABLE elevation_rasters (
    rid         serial          PRIMARY KEY,
    rast        raster          NOT NULL,
    source      text            NOT NULL,       -- 'srtm_30m' or 'copernicus_10m'
    tile_name   text,                           -- Source tile identifier (e.g. 'N05E036')
    loaded_at   timestamptz     NOT NULL DEFAULT now()
);

CREATE INDEX elevation_rasters_rast_idx ON elevation_rasters USING GIST (ST_ConvexHull(rast));

GRANT SELECT ON elevation_rasters TO sentinel_api, sentinel_joc, sentinel_worker;
GRANT INSERT ON elevation_rasters TO sentinel_worker;
GRANT USAGE ON SEQUENCE elevation_rasters_rid_seq TO sentinel_worker;
