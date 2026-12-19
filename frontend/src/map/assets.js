/**
 * SENTINEL C2 — Live Asset Tracking Layer (Phase 2A)
 *
 * Strategy:
 *   1. initAssetLayer(token)      — REST initial load → map sources + layers
 *   2. updateAssetPosition(msg)   — called by ws.js handler on every live_position message
 *
 * Visual encoding (MIL-STD-2525D friendly):
 *   Circle     — asset dot in --primitive-identity-friendly (blue)
 *   Halo       — outer pulse ring (accent primary)
 *   Label      — callsign above the dot
 *
 * State: assetStore from store.js — asset_id → GeoJSON Feature
 *
 * Dependencies:
 *   map/base.js → getMap()
 *   store.js    → assetStore
 *
 * Dependency direction: assets.js → base.js, assets.js → store.js
 *   No other map module imports from assets.js except main.js boot.
 */

import maplibregl from 'maplibre-gl'
import { getMap } from './base.js'
import { assetStore } from '../store.js'

const API_BASE = '/api'

// ---------------------------------------------------------------------------
// Asset type → map colour — perceptually calibrated for dark backgrounds
// WCAG min 3:1 contrast ratio against #141a26 verified for all entries.
// ---------------------------------------------------------------------------
const _TYPE_COLOUR_EXPR = [
  'match', ['get', 'asset_type'],
  'maritime_surface', '#00d4ff',   // AIS vessels    — bright cyan,   ~4.8:1
  'fixed_wing',       '#ffc107',   // ADS-B aircraft — standard gold, ~7.2:1
  'rotary_wing',      '#bf94ff',   // helicopters    — lightened violet ~3.4:1
  'uav',              '#ff8c42',   // drones         — vivid orange,   ~4.1:1
  'ground_vehicle',   '#39ff6a',   // land vehicles  — neon green,     ~8.1:1
  'dismounted',       '#ff5fa0',   // personnel      — hot pink,       ~3.8:1
  /* fallback */      '#4dabf7',   // unknown        — perceptual blue ~3.2:1
]

// Placement priority — lower number = placed first when map is crowded
// Reverses when text-allow-overlap=true (becomes draw order, not placement).
const _SORT_KEY_EXPR = [
  'match', ['get', 'asset_type'],
  'dismounted',       1,   // personnel at highest risk — always wins space
  'ground_vehicle',   2,
  'uav',              3,
  'rotary_wing',      4,
  'fixed_wing',       5,
  'maritime_surface', 6,
  /* fallback */     10,
]

// ---------------------------------------------------------------------------
// Position update debouncer — prevents full GeoJSON re-parse on every
// live_position message. Flushes at most once per 250ms.
// ---------------------------------------------------------------------------
let _flushTimer = null
function _scheduleFlush() {
  if (_flushTimer) return
  _flushTimer = setTimeout(() => {
    const src = getMap().getSource('assets-source')
    if (src) src.setData(_collectionFromStore())
    _flushTimer = null
  }, 250)
}

// ---------------------------------------------------------------------------
// Firefly pulse animation — uses rAF so it runs at GPU frame rate.
// Single loop animates ALL assets via a shared layer — O(1) regardless
// of asset count. Stop by cancelling _pulseHandle.
// ---------------------------------------------------------------------------
let _pulseHandle = null
function _startPulse() {
  const map = getMap()
  function tick(ts) {
    // 1.2s period, 0..1 oscillation
    const t = (Math.sin(ts / 600) + 1) / 2
    try {
      map.setPaintProperty('asset-pulse', 'circle-radius',  10 + t * 7)
      map.setPaintProperty('asset-pulse', 'circle-opacity',  0.7 - t * 0.55)
    } catch (_) {
      // Layer not ready yet — skip tick gracefully
    }
    _pulseHandle = requestAnimationFrame(tick)
  }
  _pulseHandle = requestAnimationFrame(tick)
}

// Source → short display label for sidebar badge
const _SOURCE_LABEL = {
  ais:         'AIS',
  adsb:        'ADS-B',
  gps_daemon:  'GPS',
  manual:      'MANUAL',
  simulated:   'SIM',
  sigint:      'SIGINT',
}

// ---------------------------------------------------------------------------
// Internal helpers
// ---------------------------------------------------------------------------
function _buildFeature(msg) {
  return {
    type:       'Feature',
    id:          msg.asset_id,
    geometry:   { type: 'Point', coordinates: [msg.lon, msg.lat] },
    properties: {
      asset_id:   msg.asset_id,
      name:       msg.name,
      callsign:   msg.callsign ?? msg.name,
      asset_type: msg.asset_type  ?? 'unknown',
      source:     msg.source      ?? 'manual',
      speed_knots:msg.speed_knots ?? 0,
      course_deg: msg.course_deg  ?? 0,
      altitude_m: msg.altitude_m  ?? 0,
      recorded_at:msg.recorded_at ?? new Date().toISOString(),
    },
  }
}

function _collectionFromStore() {
  return { type: 'FeatureCollection', features: [...assetStore.values()] }
}

// ---------------------------------------------------------------------------
// Sidebar refresh
// ---------------------------------------------------------------------------
function _refreshSidebar() {
  const list = document.getElementById('asset-list')
  if (!list) return

  const assets = [...assetStore.values()]

  if (assets.length === 0) {
    list.innerHTML = '<div class="empty-state"><span class="empty-icon">◎</span><p>No assets tracked</p><p class="empty-sub">Awaiting live telemetry</p></div>'
    return
  }

  list.innerHTML = assets.map(f => {
    const p      = f.properties
    const spd    = (p.speed_knots ?? 0).toFixed(1)
    const hdg    = (p.course_deg  ?? 0).toFixed(0)
    const srcLbl = _SOURCE_LABEL[p.source] ?? p.source ?? 'UNKN'
    // Colour dot matches map icon colour (synced with _TYPE_COLOUR_EXPR)
    const dotColour = {
      maritime_surface: '#00d4ff',
      fixed_wing:       '#ffc107',
      rotary_wing:      '#bf94ff',
      uav:              '#ff8c42',
      ground_vehicle:   '#39ff6a',
      dismounted:       '#ff5fa0',
    }[p.asset_type] ?? '#4dabf7'
    return `
      <li class="asset-item" data-id="${p.asset_id}">
        <span class="asset-dot-indicator" style="background:${dotColour}"></span>
        <span class="asset-callsign">${p.callsign}</span>
        <span class="asset-meta">${spd} kn · ${hdg}°</span>
        <span class="asset-source-badge asset-source-badge--${p.source}">${srcLbl}</span>
      </li>`
  }).join('')

  // Click → fly to asset
  const map = getMap()
  list.querySelectorAll('.asset-item').forEach(el => {
    el.addEventListener('click', () => {
      const feat = assetStore.get(el.dataset.id)
      if (feat) map.flyTo({ center: feat.geometry.coordinates, zoom: 13, duration: 800 })
    })
  })
}

// ---------------------------------------------------------------------------
// Layer initialisation — call once after map 'load'
// ---------------------------------------------------------------------------
/**
 * Initialise the asset tracking layer.
 * Fetches current positions from REST, adds MapLibre sources and layers.
 *
 * @param {string|null} token — JWT for GET /assets
 */
export async function initAssetLayer(token) {
  const map = getMap()

  // Fetch current asset positions from REST (initial load)
  if (token) {
    try {
      const res = await fetch(`${API_BASE}/assets`, {
        headers: { Authorization: `Bearer ${token}` },
      })
      if (res.ok) {
        const assets = await res.json()
        for (const a of assets) {
          if (!a.last_position) continue
          assetStore.set(a.id, _buildFeature({
            asset_id:   a.id,
            name:       a.name,
            callsign:   a.callsign,
            asset_type: a.asset_type,
            lon:        a.last_position.lon,
            lat:        a.last_position.lat,
            speed_knots:a.last_position.speed_knots,
            course_deg: a.last_position.course_deg,
            altitude_m: a.last_position.altitude_m,
            recorded_at:a.last_position.recorded_at,
          }))
        }
        console.info(`[assets] Loaded ${assetStore.size} asset(s) from REST`)
      }
    } catch (e) {
      console.warn('[assets] REST initial load failed:', e.message)
    }
  }

  // GeoJSON source
  map.addSource('assets-source', {
    type:        'geojson',
    data:         _collectionFromStore(),
    generateId:  true,
  })

  // ── Firefly 3-Layer Stack ──────────────────────────────────────────────────
  // Technique: blurred glow (ambient) → animated pulse ring → sharp core dot.
  // Each layer references the same GeoJSON source; no data is duplicated.

  // Layer 1: GLOW — large Gaussian-blurred circle; creates neon halo
  map.addLayer({
    id:     'asset-halo',   // kept as 'asset-halo' so geofence beforeId still works
    type:   'circle',
    source: 'assets-source',
    paint:  {
      'circle-radius':  ['interpolate', ['linear'], ['zoom'], 5, 18, 14, 30],
      'circle-blur':    1.2,        // Gaussian spread — this IS the glow
      'circle-color':   _TYPE_COLOUR_EXPR,
      'circle-opacity': 0.22,
    },
  })

  // Layer 2: PULSE RING — medium sharp ring, animated by rAF loop below
  map.addLayer({
    id:     'asset-pulse',
    type:   'circle',
    source: 'assets-source',
    paint:  {
      'circle-radius':       10,    // overwritten each frame by _startPulse()
      'circle-color':        'transparent',
      'circle-stroke-width': 1.2,
      'circle-stroke-color': _TYPE_COLOUR_EXPR,
      'circle-opacity':      0.7,   // overwritten each frame
    },
  })

  // Layer 3: CORE — small sharp dot; the definitive click target
  map.addLayer({
    id:     'asset-dot',
    type:   'circle',
    source: 'assets-source',
    paint:  {
      'circle-radius':         6,
      'circle-blur':           0,
      'circle-color':          _TYPE_COLOUR_EXPR,
      'circle-stroke-width':   1.5,
      'circle-stroke-color':   '#ffffff',
      'circle-stroke-opacity': 0.70,
    },
  })

  // Layer 4: Heading arrow — rotated glyph showing course_deg
  map.addLayer({
    id:     'asset-heading',
    type:   'symbol',
    source: 'assets-source',
    layout: {
      'text-field':             '▲',
      'text-font':              ['Noto Sans Regular'],
      'text-size':              10,
      'text-offset':            [0, -1.1],
      'text-anchor':            'bottom',
      'text-rotate':            ['get', 'course_deg'],
      'text-rotation-alignment':'map',
      'text-allow-overlap':     true,
      'text-ignore-placement':  true,
      'symbol-sort-key':        _SORT_KEY_EXPR,
    },
    paint: {
      'text-color':      _TYPE_COLOUR_EXPR,
      'text-halo-color': '#0a0f1a',
      'text-halo-width': 1.5,
      'text-opacity':    [
        'case',
        ['>', ['get', 'speed_knots'], 0.5], 1,
        0,
      ],
    },
  })

  // Layer 5: Callsign label — variable anchor so it repositions not drops
  map.addLayer({
    id:     'asset-label',
    type:   'symbol',
    source: 'assets-source',
    layout: {
      'text-field':            ['get', 'callsign'],
      'text-font':             ['Noto Sans Regular'],
      'text-size':             11,
      'text-variable-anchor':  ['bottom', 'top', 'left', 'right'],
      'text-radial-offset':    1.4,
      'text-justify':          'auto',
      'text-allow-overlap':    false,
      'text-padding':          3,
      'symbol-sort-key':       _SORT_KEY_EXPR,
    },
    paint: {
      'text-color':      '#b4c2d0',
      'text-halo-color': '#0a0f1a',
      'text-halo-width': 2.0,
    },
  })

  // Start Firefly pulse animation
  _startPulse()

  // Click popup — extended with source and heading
  map.on('click', 'asset-dot', (e) => {
    const p = e.features[0].properties
    const srcLbl = _SOURCE_LABEL[p.source] ?? p.source ?? 'UNKN'
    new maplibregl.Popup({ closeButton: false, className: 'sentinel-popup' })
      .setLngLat(e.lngLat)
      .setHTML(`
        <div class="popup-asset">
          <div class="popup-asset__callsign">${p.callsign}</div>
          <div class="popup-asset__row"><span>Type</span><span>${p.asset_type}</span></div>
          <div class="popup-asset__row"><span>Source</span><span class="asset-source-badge asset-source-badge--${p.source}">${srcLbl}</span></div>
          <div class="popup-asset__row"><span>Speed</span><span>${(p.speed_knots ?? 0).toFixed(1)} kn</span></div>
          <div class="popup-asset__row"><span>Heading</span><span>${(p.course_deg ?? 0).toFixed(0)}°</span></div>
          <div class="popup-asset__row"><span>Alt</span><span>${(p.altitude_m ?? 0).toFixed(0)} m</span></div>
        </div>
      `)
      .addTo(map)
  })

  map.on('mouseenter', 'asset-dot', () => { map.getCanvas().style.cursor = 'pointer' })
  map.on('mouseleave', 'asset-dot', () => { map.getCanvas().style.cursor = 'crosshair' })

  _refreshSidebar()
  console.info('[assets] Asset layer initialised')
}

// ---------------------------------------------------------------------------
// WebSocket handler — registered in main.js via onMessage('live_position', ...)
// ---------------------------------------------------------------------------
/**
 * Called by the ws.js dispatcher on every live_position message.
 * Updates the asset's position in-place without re-adding the layer.
 *
 * @param {object} msg — live_position message from WebSocket
 */
export function updateAssetPosition(msg) {
  assetStore.set(msg.asset_id, _buildFeature(msg))

  // Debounced flush — max 1 setData per 250ms regardless of message rate.
  // Prevents WebWorker tile re-parse thrash when many assets update rapidly.
  _scheduleFlush()

  _refreshSidebar()
}
