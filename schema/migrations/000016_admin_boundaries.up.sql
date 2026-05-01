-- SENTINEL — Migration 000016: Admin Boundaries
-- GADM administrative boundary polygons for theatre definitions.

CREATE TABLE admin_boundaries (
    id              serial                      PRIMARY KEY,
    name_0          text                        NOT NULL,   -- Country
    name_1          text,                                   -- Province/state
    name_2          text,                                   -- District/county
    admin_level     smallint                    NOT NULL,   -- 0=country, 1=province, 2=district
    boundary        geometry(MultiPolygon, 4326) NOT NULL,
    iso_code        text,
    source          text                        NOT NULL DEFAULT 'gadm',
    loaded_at       timestamptz                 NOT NULL DEFAULT now()
);

CREATE INDEX admin_boundaries_boundary_idx ON admin_boundaries USING GIST (boundary);
CREATE INDEX admin_boundaries_level_idx    ON admin_boundaries (admin_level, name_0);

GRANT SELECT ON admin_boundaries TO sentinel_api, sentinel_joc, sentinel_worker;
GRANT INSERT ON admin_boundaries TO sentinel_worker;
GRANT USAGE ON SEQUENCE admin_boundaries_id_seq TO sentinel_worker;
