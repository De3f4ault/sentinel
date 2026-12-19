/**
 * SENTINEL C2 — Geofence Layer + Breach Alert Handler (Phase 2B)
 *
 * Responsibilities:
 *   1. initGeofenceLayer(token)     — REST load → map polygon overlay + sidebar list
 *   2. addGeofenceToMap(geofence)   — add a single newly-created geofence (called by draw.js)
 *   3. handleBreachAlert(msg)       — WS breach_alert → sidebar entry + map flash
 *
 * Zone type → visual encoding (Operations Steel palette, MIL-STD-2525D consistent):
 *   exclusion   → #c0392b (hostile red)    fill 0.18 opacity
 *   observation → #c9941a (unknown amber)  fill 0.15 opacity
 *   permissive  → #27a065 (neutral green)  fill 0.15 opacity
 *   staging     → #1e6bbd (friendly blue)  fill 0.15 opacity
 *
 * Dependencies:
 *   map/base.js → getMap()
 *   store.js    → geofenceStore, breachLog, MAX_BREACH_LOG
 *   (assetStore is read from store.js to resolve callsigns — no import from assets.js)
 *
 * Dependency direction (one-directional):
 *   geofences.js → base.js
 *   geofences.js → store.js
 *   draw.js      → geofences.js (draw.js calls addGeofenceToMap after save)
 *   geofences.js does NOT import from draw.js
 *
 * DEPENDENCY ORDER (enforced by main.js boot sequence):
 *   initGeofenceLayer() must complete before openSocket() is called.
 *   geofenceStore must be populated when the first breach_alert arrives.
 */

import maplibregl from 'maplibre-gl'
import { getMap } from './base.js'
import { geofenceStore, breachLog, MAX_BREACH_LOG, assetStore, operationStore } from '../store.js'

const API_BASE = '/api'

// ---------------------------------------------------------------------------
// Zone type constants — NATO APP-6E calibrated
// ---------------------------------------------------------------------------
const ZONE_COLORS = {
  exclusion:   '#e8291e',   // NATO hostile red — WCAG 5.2:1 on dark bg
  observation: '#dfa922',   // warning amber — elevated luminance vs #c9941a
  permissive:  '#2db56e',   // neutral green — brighter than #27a065
  staging:     '#2979d4',   // friendly blue — perceptually calibrated
}

export const ZONE_LABELS = {
  exclusion:   'EXCL',
  observation: 'OBS',
  permissive:  'PERM',
  staging:     'STG',
}

// Data-driven MapLibre expressions — single source of truth
// Used in both init layers and the flash override so no values are duplicated
const ZONE_COLOR_EXPR = [
  'match', ['get', 'zone_type'],
  'exclusion',   '#e8291e',
  'observation', '#dfa922',
  'permissive',  '#2db56e',
  'staging',     '#2979d4',
  '#4b5563',
]

// Exclusion zones must have higher visual weight than permissive corridors
const ZONE_FILL_OPACITY_EXPR = [
  'match', ['get', 'zone_type'],
  'exclusion',   0.22,
  'staging',     0.18,
  'observation', 0.15,
  'permissive',  0.12,
  0.14,
]

const ZONE_STROKE_WIDTH_EXPR = [
  'match', ['get', 'zone_type'],
  'exclusion',   2.5,
  'staging',     2.0,
  'observation', 1.6,
  'permissive',  1.2,
  1.5,
]

// ---------------------------------------------------------------------------
// Operation filter state
// Transient UI state — not in the store (it resets on refresh, not persisted).
// Set by the operations sidebar when a card is clicked/deselected.
// ---------------------------------------------------------------------------
let _activeOperationFilter = null   // operation_id string | null

/**
 * Set the active operation filter for the geofence sidebar.
 * Pass null to show all geofences.
 * @param {string|null} operationId
 */
export function setActiveOperationFilter(operationId) {
  _activeOperationFilter = operationId
  _refreshGeofenceSidebar()
}

function _buildFeatureCollection(geofences) {
  return {
    type: 'FeatureCollection',
    features: geofences.map(g => ({
      type:       'Feature',
      id:          g.id,
      geometry:    g.geometry,
      properties: {
        id:        g.id,
        name:      g.name,
        zone_type: g.zone_type,
        priority:  g.priority,
        label:     ZONE_LABELS[g.zone_type] ?? g.zone_type.slice(0, 4).toUpperCase(),
      },
    })),
  }
}

function _refreshGeofenceSidebar() {
  const list  = document.getElementById('geofence-list')
  const empty = document.getElementById('geofence-empty')
  if (!list) return

  let zones = [...geofenceStore.values()]

  // Apply operation filter — show only geofences linked to the active operation
  if (_activeOperationFilter) {
    zones = zones.filter(g => g.operation_id === _activeOperationFilter)
  }

  if (zones.length === 0) {
    const filterNote = _activeOperationFilter
      ? `<p class="empty-sub">No geofences for this operation</p>`
      : ''
    list.innerHTML = `
      <div class="empty-state" id="geofence-empty">
        <span class="empty-icon">◎</span>
        <p>No geofences defined</p>
        ${filterNote || '<p class="empty-sub">Use ＋ to draw a zone</p>'}
      </div>`
    return
  }

  if (empty) empty.style.display = 'none'

  // Operation name badge — shown when a geofence is linked
  const items = zones.map(g => {
    const opBadge = g.operation_id && operationStore[g.operation_id]
      ? `<span class="gf-op-badge" title="Linked to ${operationStore[g.operation_id].name}">
           ${operationStore[g.operation_id].code}
         </span>`
      : ''
    return `
    <div class="geofence-item" data-id="${g.id}"
         style="--zone-color:${ZONE_COLORS[g.zone_type] ?? '#4b5563'}">
      <span class="zone-badge">${ZONE_LABELS[g.zone_type] ?? '?'}</span>
      <span class="geofence-name">${g.name}</span>
      ${opBadge}
    </div>`
  }).join('')

  list.innerHTML = (empty ? empty.outerHTML : '') + items

  const newEmpty = list.querySelector('#geofence-empty')
  if (newEmpty) newEmpty.style.display = 'none'
}

function _resolveAssetCallsign(asset_id) {
  // Read from shared assetStore — no circular import (both read from store.js)
  const feat = assetStore.get(asset_id)
  if (feat) return feat.properties.callsign ?? feat.properties.name ?? asset_id.slice(0, 8) + '…'

  // Fallback: read from sidebar DOM if store not yet populated
  const el = document.querySelector(`.asset-item[data-id="${asset_id}"]`)
  if (el) {
    const cs = el.querySelector('.asset-callsign')
    if (cs) return cs.textContent.trim()
  }
  return asset_id.slice(0, 8) + '…'
}

function _renderBreachSidebar() {
  const list  = document.getElementById('breach-list')
  const empty = document.getElementById('breach-empty')
  if (!list) return

  if (breachLog.length === 0) {
    if (empty) empty.style.display = ''
    return
  }

  if (empty) empty.style.display = 'none'

  const now   = Date.now()
  const items = breachLog.map(b => {
    const age    = Math.round((now - b.detected_at.getTime()) / 1000)
    const ageStr = age < 60 ? `${age}s ago` : `${Math.round(age / 60)}m ago`
    const color  = ZONE_COLORS[b.zone_type] ?? '#4b5563'
    const icon   = b.breach_type === 'entry' ? '▶' : '◀'
    return `
      <div class="breach-item breach-item--${b.breach_type}"
           style="--breach-color:${color}"
           data-seq="${b.seq}">
        <div class="breach-item__header">
          <span class="breach-icon">${icon}</span>
          <span class="breach-callsign">${b.callsign}</span>
          <span class="breach-age">${ageStr}</span>
        </div>
        <div class="breach-item__body">
          <span class="breach-zone">${b.geofence_name}</span>
          <span class="breach-type">${b.breach_type.toUpperCase()}</span>
        </div>
      </div>`
  }).join('')

  list.innerHTML = (empty ? empty.outerHTML : '') + items
  const newEmpty = list.querySelector('#breach-empty')
  if (newEmpty) newEmpty.style.display = 'none'
}

function _flashGeofence(geofence_id, zoneType) {
  const map   = getMap()
  const color = ZONE_COLORS[zoneType] ?? '#e8291e'
  let   tick  = 0

  const interval = setInterval(() => {
    tick++
    const opacity = tick % 2 === 0 ? 0.15 : 0.65
    try {
      // Flash uses ZONE_COLOR_EXPR so colors stay in sync with init definition
      map.setPaintProperty('geofence-fill', 'fill-color', [
        'case',
        ['==', ['get', 'id'], geofence_id], color,
        ZONE_COLOR_EXPR,
      ])
      map.setPaintProperty('geofence-fill', 'fill-opacity', [
        'case',
        ['==', ['get', 'id'], geofence_id], opacity,
        ZONE_FILL_OPACITY_EXPR,
      ])
    } catch (_) {}

    if (tick >= 6) {   // 3 flashes × 333ms ≈ 2s
      clearInterval(interval)
      try {
        map.setPaintProperty('geofence-fill', 'fill-color',   ZONE_COLOR_EXPR)
        map.setPaintProperty('geofence-fill', 'fill-opacity', ZONE_FILL_OPACITY_EXPR)
      } catch (_) {}
    }
  }, 333)
}

// ---------------------------------------------------------------------------
// Exported API
// ---------------------------------------------------------------------------

/**
 * Fetch active geofences via REST, render as polygon overlays on the map,
 * populate geofenceStore, and update the sidebar list.
 *
 * @param {string|null} token — JWT for GET /geofences
 */
export async function initGeofenceLayer(token) {
  const map = getMap()
  let geofences = []

  if (token) {
    try {
      const res = await fetch(`${API_BASE}/geofences`, {
        headers: { Authorization: `Bearer ${token}` },
      })
      if (res.ok) {
        geofences = await res.json()
        for (const g of geofences) geofenceStore.set(g.id, g)
        console.info(`[geofence] Loaded ${geofences.length} geofence(s) from REST`)
      } else {
        console.warn('[geofence] REST load returned', res.status)
      }
    } catch (e) {
      console.warn('[geofence] REST load failed:', e.message)
    }
  }

  const fc = _buildFeatureCollection(geofences)
  map.addSource('geofences-source', { type: 'geojson', data: fc })

  // Fill layer
  map.addLayer({
    id:     'geofence-fill',
    type:   'fill',
    source: 'geofences-source',
    paint:  {
      'fill-color':   ZONE_COLOR_EXPR,
      'fill-opacity': ZONE_FILL_OPACITY_EXPR,
    },
  }, 'asset-halo')   // Insert below asset layer

  // Stroke casing layer — dark backing so lines survive on all terrain types
  map.addLayer({
    id:     'geofence-stroke-casing',
    type:   'line',
    source: 'geofences-source',
    paint:  {
      'line-color':   '#0a0f1a',
      'line-width':   [
        'match', ['get', 'zone_type'],
        'exclusion',   5.5,
        'staging',     4.5,
        'observation', 3.5,
        'permissive',  3.0,
        3.0,
      ],
      'line-opacity': 0.75,
    },
  }, 'asset-halo')

  // Stroke layer — thematic color on top of casing
  map.addLayer({
    id:     'geofence-stroke',
    type:   'line',
    source: 'geofences-source',
    paint:  {
      'line-color':   ZONE_COLOR_EXPR,
      'line-width':   ZONE_STROKE_WIDTH_EXPR,
      'line-opacity': 0.88,
    },
  }, 'asset-halo')

  // Click popup
  map.on('click', 'geofence-fill', (e) => {
    const p = e.features[0].properties
    new maplibregl.Popup({ closeButton: false, className: 'sentinel-popup' })
      .setLngLat(e.lngLat)
      .setHTML(`
        <div class="popup-asset">
          <div class="popup-asset__callsign">${p.name}</div>
          <div class="popup-asset__row"><span>Type</span><span>${p.zone_type.toUpperCase()}</span></div>
          <div class="popup-asset__row"><span>Priority</span><span>${p.priority}</span></div>
          <div class="popup-asset__row"><span>Status</span><span>ACTIVE</span></div>
        </div>
      `)
      .addTo(map)
  })

  map.on('mouseenter', 'geofence-fill', () => { map.getCanvas().style.cursor = 'default' })
  map.on('mouseleave', 'geofence-fill', () => { map.getCanvas().style.cursor = 'crosshair' })

  _refreshGeofenceSidebar()
  console.info('[geofence] Overlay layer initialised')
}

/** Add a single newly-created geofence to the map source and store. */
export function addGeofenceToMap(geofence) {
  const map = getMap()
  geofenceStore.set(geofence.id, geofence)

  const src = map.getSource('geofences-source')
  if (!src) return

  const existing = src._data ?? { type: 'FeatureCollection', features: [] }
  existing.features.push({
    type:       'Feature',
    id:          geofence.id,
    geometry:    geofence.geometry,
    properties: {
      id:        geofence.id,
      name:      geofence.name,
      zone_type: geofence.zone_type,
      priority:  geofence.priority,
      label:     ZONE_LABELS[geofence.zone_type] ?? geofence.zone_type.slice(0, 4).toUpperCase(),
    },
  })
  src.setData(existing)

  _refreshGeofenceSidebar()
}

/**
 * Handles a breach_alert WebSocket message.
 * Registered in main.js via onMessage('breach_alert', handleBreachAlert).
 *
 * @param {object} msg — breach_alert message from WebSocket
 */
export function handleBreachAlert(msg) {
  const geofence     = geofenceStore.get(msg.geofence_id)
  const geofenceName = geofence?.name ?? `Zone ${msg.geofence_id.slice(0, 8)}`
  const zoneType     = geofence?.zone_type ?? 'exclusion'
  const assetCallsign = _resolveAssetCallsign(msg.asset_id)

  const ts = new Date(msg.detected_at)
  const entry = {
    seq:           msg.seq,
    asset_id:      msg.asset_id,
    geofence_id:   msg.geofence_id,
    breach_type:   msg.breach_type,
    geofence_name: geofenceName,
    zone_type:     zoneType,
    callsign:      assetCallsign,
    detected_at:   ts,
  }

  breachLog.unshift(entry)
  if (breachLog.length > MAX_BREACH_LOG) breachLog.pop()

  _renderBreachSidebar()
  _flashGeofence(msg.geofence_id, zoneType)

  console.warn(
    `[breach] ${msg.breach_type.toUpperCase()} — ${assetCallsign} / ${geofenceName} @ ${ts.toISOString()}`
  )
}
