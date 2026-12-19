/**
 * SENTINEL C2 — Terrain, Satellite & Basemap Toggle
 *
 * Responsibilities:
 *   - Terrarium DEM hillshade + 3D terrain
 *   - Sky / atmosphere layer
 *   - Sentinel-2 L2A satellite imagery (COG protocol)
 *   - Basemap mode cycling (hybrid → satellite → vector)
 *
 * Exports:
 *   addTerrainLayers()    — adds DEM hillshade + 3D terrain + sky
 *   addSatelliteLayer()   — adds Sentinel-2 raster layer
 *   wireBasemapToggle()   — wires the ⊞ button to cycle basemap modes
 *
 * Dependencies:
 *   map/base.js → getMap()
 */

import { getMap } from './base.js'

// ---------------------------------------------------------------------------
// Elevation tiles — AWS Terrain Tiles (Terrarium encoding)
// ---------------------------------------------------------------------------
const TERRARIUM_TILES = 'https://s3.amazonaws.com/elevation-tiles-prod/terrarium/{z}/{x}/{y}.png'

// ---------------------------------------------------------------------------
// Satellite imagery — ESRI World Imagery (global, free, no API key)
//
// Why ESRI instead of the Sentinel-2 COG:
//   • The Sentinel-2 COG was a single MGRS 37NFG tile (S Ethiopia/N Kenya).
//     That tile does NOT cover Nairobi — hybrid mode was showing blank tiles.
//   • ESRI World Imagery is global Maxar/Airbus HR imagery — same source
//     as Google Earth and ArcGIS Online, works everywhere in HOA.
//   • No API key required for reasonable dev/operational use.
//
// Production: set VITE_SAT_TILES_URL to a TiTiler endpoint for full COG control.
// ---------------------------------------------------------------------------
const _SAT_XYZ_DEV = 'https://server.arcgisonline.com/ArcGIS/rest/services/World_Imagery/MapServer/tile/{z}/{y}/{x}'
const SAT_URL = import.meta.env.VITE_SAT_TILES_URL ?? _SAT_XYZ_DEV

// ---------------------------------------------------------------------------
// Basemap mode — persisted at module scope
// ---------------------------------------------------------------------------
const BASEMAP_MODES = ['hybrid', 'satellite', 'nightops', 'vector']
const MODE_ICON     = { hybrid: '⊞', satellite: '⊙', nightops: '☾', vector: '▦' }
const MODE_LABEL    = { hybrid: 'HYBRID', satellite: 'SATELLITE', nightops: 'NIGHT OPS', vector: 'VECTOR' }

// ---------------------------------------------------------------------------
// Per-mode satellite paint profiles
// Production C2 systems ALWAYS desaturate satellite imagery — it must recede
// behind operational overlays, not compete with them.
// ---------------------------------------------------------------------------
const MODE_SAT_PAINT = {
  hybrid: {
    'raster-opacity':         0.65,
    'raster-saturation':     -0.65,   // desaturate — overlays must dominate
    'raster-contrast':        0.15,
    'raster-brightness-min':  0.04,
    'raster-brightness-max':  0.55,   // cap brightness below tactical overlays
    'raster-hue-rotate':      0,
  },
  satellite: {
    'raster-opacity':         0.92,
    'raster-saturation':     -0.30,   // still desaturate; less aggressive
    'raster-contrast':        0.20,
    'raster-brightness-min':  0.05,
    'raster-brightness-max':  0.80,
    'raster-hue-rotate':      0,
  },
  nightops: {
    'raster-opacity':         0.75,
    'raster-saturation':     -1.00,   // full grayscale — preserve night vision
    'raster-contrast':        0.30,
    'raster-brightness-min':  0.02,
    'raster-brightness-max':  0.35,   // dark canvas — tactical overlays pop
    'raster-hue-rotate':      190,    // cool blue shift — standard night-ops
  },
  vector: {
    'raster-opacity':         0.0,
    'raster-saturation':      0,
    'raster-contrast':        0,
    'raster-brightness-min':  0,
    'raster-brightness-max':  1,
    'raster-hue-rotate':      0,
  },
}

// Per-mode hillshade — terrain must read in vector mode, recede in satellite
const MODE_HILLSHADE_PAINT = {
  hybrid:    { exaggeration: 0.45, shadow: 'rgba(0,5,20,0.55)', highlight: 'rgba(200,220,255,0.40)' },
  satellite: { exaggeration: 0.25, shadow: 'rgba(0,5,20,0.30)', highlight: 'rgba(200,220,255,0.20)' },
  nightops:  { exaggeration: 0.55, shadow: 'rgba(0,0,30,0.70)',  highlight: 'rgba(140,180,255,0.30)' },
  vector:    { exaggeration: 0.65, shadow: 'rgba(0,5,20,0.70)', highlight: 'rgba(200,220,255,0.50)' },
}

let _basemapMode = 'hybrid'

// ---------------------------------------------------------------------------
// Terrain, hillshade, and atmosphere
// ---------------------------------------------------------------------------
export function addTerrainLayers() {
  const map = getMap()

  // Two separate raster-dem sources — MapLibre requires this for optimal quality.
  map.addSource('terrain-dem-hillshade', {
    type:        'raster-dem',
    tiles:       [TERRARIUM_TILES],
    tileSize:    256,
    encoding:    'terrarium',
    maxzoom:     14,
    attribution: 'Terrain © Mapzen/AWS',
  })

  map.addSource('terrain-dem-3d', {
    type:     'raster-dem',
    tiles:    [TERRARIUM_TILES],
    tileSize: 256,
    encoding: 'terrarium',
    maxzoom:  14,
  })

  const initHill = MODE_HILLSHADE_PAINT[_basemapMode]
  map.addLayer({
    id:     'hillshade',
    type:   'hillshade',
    source: 'terrain-dem-hillshade',
    paint:  {
      'hillshade-exaggeration':           initHill.exaggeration,
      'hillshade-illumination-direction': 335,
      'hillshade-shadow-color':           initHill.shadow,
      'hillshade-highlight-color':        initHill.highlight,
      'hillshade-accent-color':           'rgba(0, 212, 255, 0.04)',
    },
  }, 'building')

  map.setTerrain({
    source:       'terrain-dem-3d',
    exaggeration: 1.4,
  })

  // Sky — dark military dusk aesthetic
  map.setSky({
    'sky-color':         '#0d1520',
    'sky-horizon-blend':  0.03,
    'horizon-color':     '#151f2e',
    'horizon-fog-blend':  0.5,
    'fog-color':         '#1a2535',
    'fog-ground-blend':   0.45,
    'atmosphere-blend': [
      'interpolate', ['linear'], ['zoom'],
      0, 0.8,
      10, 0.2,
      14, 0,
    ],
  })
}

// ---------------------------------------------------------------------------
// Satellite imagery
// ---------------------------------------------------------------------------
export function addSatelliteLayer() {
  const map = getMap()

  map.addSource('sentinel2', {
    type:        'raster',
    tiles:       [SAT_URL],   // XYZ tile URL — no COG protocol needed
    tileSize:    256,
    maxzoom:     19,
    attribution: 'Imagery © Esri · Maxar · Airbus · USGS',
  })

  map.addLayer({
    id:     'sentinel2-sat',
    type:   'raster',
    source: 'sentinel2',
    paint:  {
      ...MODE_SAT_PAINT[_basemapMode],
      'raster-fade-duration': 400,
    },
  }, 'hillshade')

  console.info('[SENTINEL] Satellite source: Sentinel-2 L2A · Copernicus / ESA')
}

// ---------------------------------------------------------------------------
// Basemap toggle — cycles hybrid → satellite → vector
// ---------------------------------------------------------------------------
export function wireBasemapToggle() {
  const map = getMap()
  const btn = document.getElementById('btn-layers')
  if (!btn) return

  btn.textContent = MODE_ICON[_basemapMode]
  btn.title       = `Basemap: ${MODE_LABEL[_basemapMode]} — click to cycle`

  btn.addEventListener('click', () => {
    const nextIdx = (BASEMAP_MODES.indexOf(_basemapMode) + 1) % BASEMAP_MODES.length
    _basemapMode  = BASEMAP_MODES[nextIdx]

    // Apply full satellite paint profile — not just opacity
    if (map.getLayer('sentinel2-sat')) {
      const satPaint = MODE_SAT_PAINT[_basemapMode]
      for (const [prop, val] of Object.entries(satPaint)) {
        map.setPaintProperty('sentinel2-sat', prop, val)
      }
    }

    // Apply hillshade profile
    if (map.getLayer('hillshade')) {
      const hill = MODE_HILLSHADE_PAINT[_basemapMode]
      map.setPaintProperty('hillshade', 'hillshade-exaggeration',  hill.exaggeration)
      map.setPaintProperty('hillshade', 'hillshade-shadow-color',   hill.shadow)
      map.setPaintProperty('hillshade', 'hillshade-highlight-color', hill.highlight)
    }

    btn.textContent = MODE_ICON[_basemapMode]
    btn.title       = `Basemap: ${MODE_LABEL[_basemapMode]} — click to cycle`

    const sbSystem = document.getElementById('sb-system')
    if (sbSystem) {
      sbSystem.textContent = `${MODE_LABEL[_basemapMode]} MODE`
      setTimeout(() => { sbSystem.textContent = 'SYSTEM READY' }, 2000)
    }

    console.info(`[SENTINEL] Basemap → ${_basemapMode}`)
  })
}
