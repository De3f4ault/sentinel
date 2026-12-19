/**
 * SENTINEL C2 — Map Base (Phase 2A+)
 *
 * Responsibilities:
 *   - Map construction and MapLibre configuration
 *   - Navigation controls and scale bar
 *   - Cursor coordinate status bar
 *   - wireRecentre() button
 *   - getMap() singleton accessor — call this instead of passing map as parameter
 *
 * Exports:
 *   initMap()       — constructs and returns the MapLibre map instance
 *   getMap()        — returns the singleton map instance (call after initMap)
 *   wireRecentre()  — wires the re-centre button
 *
 * All configuration is read from import.meta.env.VITE_THEATRE_* (theatre.env).
 * No values are hardcoded. Change theatre.env → rebuild → different theatre.
 */

import maplibregl from 'maplibre-gl'
import { cogProtocol } from '@geomatico/maplibre-cog-protocol'

// Register COG protocol — enables cog:// for Sentinel-2 streaming.
maplibregl.addProtocol('cog', cogProtocol)

// ---------------------------------------------------------------------------
// Theatre constants from theatre.env (injected by vite.config.js)
// ---------------------------------------------------------------------------
export const CENTRE_LON = parseFloat(import.meta.env.VITE_THEATRE_CENTRE_LON ?? '46.0')
export const CENTRE_LAT = parseFloat(import.meta.env.VITE_THEATRE_CENTRE_LAT ?? '8.0')
export const ZOOM       = parseFloat(import.meta.env.VITE_THEATRE_ZOOM        ?? '5')
export const BBOX_WEST  = parseFloat(import.meta.env.VITE_THEATRE_BBOX_WEST   ?? '33.0')
export const BBOX_SOUTH = parseFloat(import.meta.env.VITE_THEATRE_BBOX_SOUTH  ?? '-2.0')
export const BBOX_EAST  = parseFloat(import.meta.env.VITE_THEATRE_BBOX_EAST   ?? '52.0')
export const BBOX_NORTH = parseFloat(import.meta.env.VITE_THEATRE_BBOX_NORTH  ?? '18.0')

// Stadia Maps — alidade_smooth_dark is a production-quality dark basemap.
// Free for localhost development (no API key required).
// Upgrade: add ?api_key=<key> to the URL for production deployment.
const BASEMAP_STYLE = 'https://tiles.stadiamaps.com/styles/alidade_smooth_dark.json'

// ---------------------------------------------------------------------------
// Singleton map instance
// ---------------------------------------------------------------------------
let _map = null

/** Return the singleton MapLibre map instance. Throws if called before initMap(). */
export function getMap() {
  if (!_map) throw new Error('[base] getMap() called before initMap()')
  return _map
}

// ---------------------------------------------------------------------------
// Map initialisation
// ---------------------------------------------------------------------------
export function initMap() {
  _map = new maplibregl.Map({
    container: 'map',
    style:     BASEMAP_STYLE,
    center:    [CENTRE_LON, CENTRE_LAT],
    zoom:      ZOOM,

    // Slight initial pitch — reveals terrain depth immediately on load
    pitch:   20,
    bearing: 0,

    minZoom:  3,
    maxZoom:  18,
    maxPitch: 75,

    maxBounds: [
      [BBOX_WEST - 5, BBOX_SOUTH - 5],
      [BBOX_EAST + 5, BBOX_NORTH + 5],
    ],

    attributionControl: false,
    antialias: true,

    // Render at full device pixel ratio — critical for retina displays.
    pixelRatio: Math.min(window.devicePixelRatio || 1, 2),

    // Pass all requests through unchanged.
    // In air-gap environments tile/glyph fetches to external CDNs will fail;
    // map.on('error') in main.js absorbs those non-fatal failures without the
    // empty-protobuf trick that previously poisoned the glyph cache.
    transformRequest(url, _resourceType) {
      return { url }
    },
  })

  // --- Controls ---
  _map.addControl(
    new maplibregl.NavigationControl({ showCompass: true, visualizePitch: true }),
    'top-left'
  )
  _map.addControl(new maplibregl.ScaleControl({ unit: 'metric' }), 'bottom-left')
  _map.addControl(new maplibregl.AttributionControl({ compact: true }), 'bottom-right')

  // --- Cursor coordinates in status bar ---
  const sbCoords = document.getElementById('sb-coords')
  const sbZoom   = document.getElementById('sb-zoom')

  _map.on('mousemove', (e) => {
    const { lng, lat } = e.lngLat
    sbCoords.textContent = `${lat.toFixed(4)}°N  ${lng.toFixed(4)}°E`
  })
  _map.on('mouseleave', () => { sbCoords.textContent = '—' })
  _map.on('zoom', () => { sbZoom.textContent = `zoom: ${_map.getZoom().toFixed(1)}` })

  return _map
}

// ---------------------------------------------------------------------------
// Re-centre button
// ---------------------------------------------------------------------------
export function wireRecentre() {
  const map = getMap()
  document.getElementById('btn-recenter')?.addEventListener('click', () => {
    map.flyTo({
      center:   [CENTRE_LON, CENTRE_LAT],
      zoom:     ZOOM,
      pitch:    20,
      bearing:  0,
      duration: 1400,
      easing:   (t) => t < 0.5 ? 2 * t * t : -1 + (4 - 2 * t) * t,
    })
  })
}
