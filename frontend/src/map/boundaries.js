/**
 * SENTINEL C2 — Admin Boundary Layers
 *
 * Responsibilities:
 *   - Fetch all three GADM admin levels in parallel from REST
 *   - Add GeoJSON sources and styled line/fill layers
 *   - Wire hover interaction (level 1 — primary operational level)
 *   - Progressive detail revelation: level 0 at zoom 3–6, level 1 at 5–8, level 2 at 7–14
 *
 * Exports:
 *   loadBoundaryLayers() — async, call after map 'load' event
 *
 * Dependencies:
 *   map/base.js    → getMap()
 *   map/palette.js → readToken()
 */

import { getMap } from './base.js'
import { readToken } from './palette.js'

const API_BASE = '/api'

// ---------------------------------------------------------------------------
// Admin boundary layers with zoom-driven level switching
// ---------------------------------------------------------------------------
export async function loadBoundaryLayers() {
  const map      = getMap()
  const sbSystem = document.getElementById('sb-system')

  // Fetch all three levels in parallel
  const [res0, res1, res2] = await Promise.all([
    fetch(`${API_BASE}/boundaries?level=0`).catch(() => null),
    fetch(`${API_BASE}/boundaries?level=1`).catch(() => null),
    fetch(`${API_BASE}/boundaries?level=2`).catch(() => null),
  ])

  const all404 = [res0, res1, res2].every(r => !r || r.status === 404)
  if (all404) {
    console.info('[map] No boundary data loaded. Run make load-gadm.')
    if (sbSystem) sbSystem.textContent = 'NO THEATRE DATA — run make load-gadm'
    return
  }

  const [geo0, geo1, geo2] = await Promise.all([
    res0?.ok ? res0.json() : Promise.resolve(null),
    res1?.ok ? res1.json() : Promise.resolve(null),
    res2?.ok ? res2.json() : Promise.resolve(null),
  ])

  const totalFeatures = [geo0, geo1, geo2]
    .filter(Boolean)
    .reduce((n, g) => n + (g.features?.length ?? 0), 0)

  if (totalFeatures === 0) return

  // --- Sources ---
  if (geo0) map.addSource('boundaries-l0', { type: 'geojson', data: geo0, generateId: true })
  if (geo1) map.addSource('boundaries-l1', { type: 'geojson', data: geo1, generateId: true })
  if (geo2) map.addSource('boundaries-l2', { type: 'geojson', data: geo2, generateId: true })

  // --- Fill layers (hover highlight) ---
  const hoverColour = readToken('--color-interactive')
  const fillLayerDef = (id, source, minzoom, maxzoom) => ({
    id,
    type:    'fill',
    source,
    minzoom,
    maxzoom,
    paint:   {
      'fill-color':   hoverColour,
      'fill-opacity': ['case', ['boolean', ['feature-state', 'hover'], false], 0.12, 0.0],
    },
  })

  if (geo0) map.addLayer(fillLayerDef('fill-l0', 'boundaries-l0', 3, 5.5))
  if (geo1) map.addLayer(fillLayerDef('fill-l1', 'boundaries-l1', 5, 8))
  if (geo2) map.addLayer(fillLayerDef('fill-l2', 'boundaries-l2', 7, 15))

  // --- Line layers with casing ---
  // Each level: dark casing layer (wide) + thematic line on top (narrow).
  // Casing ensures borders are legible against any terrain colour.
  // Opacity uses interpolate on zoom for smooth fade-in (no hard pop).
  const lineLayerDef = (id, source, minzoom, maxzoom, color, width, opacity) => ({
    id,
    type:    'line',
    source,
    minzoom,
    maxzoom,
    paint:   {
      'line-color':   color,
      'line-width':   width,
      'line-opacity': [
        'interpolate', ['linear'], ['zoom'],
        minzoom - 0.3, 0,
        minzoom + 0.3, opacity,
      ],
    },
    layout:  { 'line-cap': 'round', 'line-join': 'round' },
  })

  const casingLayerDef = (id, source, minzoom, maxzoom, width, opacity) => ({
    id,
    type:    'line',
    source,
    minzoom,
    maxzoom,
    paint:   {
      'line-color':   '#0a0f1a',
      'line-width':   width,
      'line-opacity': [
        'interpolate', ['linear'], ['zoom'],
        minzoom - 0.3, 0,
        minzoom + 0.3, opacity,
      ],
    },
    layout:  { 'line-cap': 'round', 'line-join': 'round' },
  })

  // Level 0: country borders — strongest, always visible once loaded
  if (geo0) map.addLayer(casingLayerDef('line-l0-casing', 'boundaries-l0', 3, 15, 4.5, 0.80))
  if (geo0) map.addLayer(lineLayerDef(
    'line-l0', 'boundaries-l0', 3, 15,
    readToken('--color-map-boundary-strong'), 1.8, 0.92
  ))
  // Level 1: regions
  if (geo1) map.addLayer(casingLayerDef('line-l1-casing', 'boundaries-l1', 5, 15, 2.8, 0.65))
  if (geo1) map.addLayer(lineLayerDef(
    'line-l1', 'boundaries-l1', 5, 15,
    readToken('--color-map-boundary'), 1.0, 0.72
  ))
  // Level 2: districts — subtlest
  if (geo2) map.addLayer(casingLayerDef('line-l2-casing', 'boundaries-l2', 7, 15, 1.8, 0.45))
  if (geo2) map.addLayer(lineLayerDef(
    'line-l2', 'boundaries-l2', 7, 15,
    readToken('--color-map-boundary'), 0.6, 0.58
  ))

  // --- Hover interaction (all levels) ---
  let hoveredId     = null
  let hoveredSource = null

  const attachHover = (fillId, source) => {
    map.on('mousemove', fillId, (e) => {
      if (e.features.length === 0) return
      if (hoveredId !== null && hoveredSource) {
        map.setFeatureState({ source: hoveredSource, id: hoveredId }, { hover: false })
      }
      hoveredId     = e.features[0].id
      hoveredSource = source
      map.setFeatureState({ source, id: hoveredId }, { hover: true })

      const p     = e.features[0].properties
      const label = [p.name_1 ?? p.name_0, p.iso_code].filter(Boolean).join(' · ')
      if (sbSystem) sbSystem.textContent = label
    })

    map.on('mouseleave', fillId, () => {
      if (hoveredId !== null && hoveredSource) {
        map.setFeatureState({ source: hoveredSource, id: hoveredId }, { hover: false })
      }
      hoveredId = hoveredSource = null
      if (sbSystem) sbSystem.textContent = 'SYSTEM READY'
    })
  }

  if (geo0) attachHover('fill-l0', 'boundaries-l0')
  if (geo1) attachHover('fill-l1', 'boundaries-l1')
  if (geo2) attachHover('fill-l2', 'boundaries-l2')

  map.getCanvas().style.cursor = 'crosshair'

  const l1count = geo1?.features?.length ?? 0
  if (sbSystem) sbSystem.textContent = `SYSTEM READY · ${l1count} regions loaded`
  console.info(`[map] Boundary layers loaded: ${totalFeatures} total features across 3 levels`)
}
