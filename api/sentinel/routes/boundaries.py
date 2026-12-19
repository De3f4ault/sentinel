"""
SENTINEL — Administrative Boundary GeoJSON Endpoint

Serves GADM admin boundaries as GeoJSON FeatureCollections for the
MapLibre frontend. No authentication required — admin boundaries are
not tenant-scoped data.

Routes:
    GET /boundaries        → GeoJSON for a given admin level
    GET /boundaries/stats  → Row count per country/level (for debugging)

Simplification is applied server-side to reduce transfer size.
At zoom 5 (theatre overview), 0.01° tolerance ≈ 1 km — sufficient
for visual boundary rendering. Use level=2 + smaller tolerance only
when zoomed in.
"""

import json

from fastapi import APIRouter, HTTPException, Query
from fastapi.responses import JSONResponse

from sentinel.db.connection import system_transaction

router = APIRouter(prefix="/boundaries", tags=["Boundaries"])

# Simplification tolerance per admin level — coarser at higher levels
_SIMPLIFY = {0: 0.02, 1: 0.01, 2: 0.005}


@router.get(
    "",
    summary="Admin boundaries as GeoJSON",
    description=(
        "Returns GADM administrative boundaries for the theatre as a "
        "GeoJSON FeatureCollection. Use `level` to select the granularity: "
        "0=country, 1=region/province, 2=district."
    ),
)
async def get_boundaries(
    level: int = Query(default=1, ge=0, le=2, description="Admin level: 0=country, 1=region, 2=district"),
    iso: str | None = Query(default=None, description="Filter by ISO3 country code, e.g. ETH"),
):
    """
    Return admin boundaries as GeoJSON FeatureCollection.

    Geometry is simplified server-side. The simplification tolerance is
    tuned per admin level to balance visual quality against transfer size.
    """
    tolerance = _SIMPLIFY[level]

    conditions = ["admin_level = $1"]
    params: list = [level]

    if iso:
        params.append(iso.upper())
        conditions.append(f"iso_code = ${len(params)}")

    where = " AND ".join(conditions)

    sql = f"""
        SELECT
            id,
            name_0,
            name_1,
            name_2,
            admin_level,
            iso_code,
            ST_AsGeoJSON(
                ST_Simplify(boundary, {tolerance}),
                6        -- decimal places
            ) AS geometry
        FROM admin_boundaries
        WHERE {where}
        ORDER BY iso_code, name_0, name_1 NULLS LAST, name_2 NULLS LAST
    """  # noqa: S608 — no user input in table name or column list

    async with system_transaction() as conn:
        rows = await conn.fetch(sql, *params)

    if not rows:
        raise HTTPException(
            status_code=404,
            detail=f"No boundaries found for level={level}"
            + (f" iso={iso}" if iso else "")
            + ". Run make load-gadm to ingest data.",
        )

    features = []
    for row in rows:
        geom = json.loads(row["geometry"]) if row["geometry"] else None
        if geom is None:
            continue
        features.append({
            "type": "Feature",
            "id": row["id"],
            "geometry": geom,
            "properties": {
                "id":          row["id"],
                "name_0":      row["name_0"],
                "name_1":      row["name_1"],
                "name_2":      row["name_2"],
                "admin_level": row["admin_level"],
                "iso_code":    row["iso_code"],
            },
        })

    return JSONResponse(
        content={"type": "FeatureCollection", "features": features},
        headers={
            # Allow the frontend to cache — boundaries change only on load-gadm
            "Cache-Control": "public, max-age=3600",
            "X-Feature-Count": str(len(features)),
        },
    )


@router.get("/stats", summary="Boundary row counts by country and level")
async def get_boundary_stats():
    """Diagnostic endpoint — row counts per country/level. Confirms data is loaded."""
    sql = """
        SELECT iso_code, admin_level, count(*) AS count
        FROM admin_boundaries
        GROUP BY iso_code, admin_level
        ORDER BY iso_code, admin_level
    """
    async with system_transaction() as conn:
        rows = await conn.fetch(sql)

    if not rows:
        return JSONResponse(
            content={"loaded": False, "message": "No boundaries loaded. Run make load-gadm."},
            status_code=200,
        )

    return {
        "loaded": True,
        "total": sum(r["count"] for r in rows),
        "by_country": [
            {"iso_code": r["iso_code"], "admin_level": r["admin_level"], "count": r["count"]}
            for r in rows
        ],
    }
