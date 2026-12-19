/**
 * SENTINEL C2 — Terra-Draw Polygon Draw Tool (Phase 2B)
 *
 * Responsibilities:
 *   - initDrawTool(token)  — wire the draw button, lazy-init terra-draw on first press
 *   - _onPolygonFinished() — POST /geofences, add result to map via geofences.js
 *
 * The draw tool is an input mechanism only — it does NOT manage rendering.
 * Once a polygon is saved, control passes to addGeofenceToMap() in geofences.js.
 *
 * Dependencies:
 *   map/base.js      → getMap()
 *   map/geofences.js → addGeofenceToMap()   ← one-directional only
 *
 * Dependency direction: draw.js → geofences.js → store.js
 *   geofences.js does NOT import from draw.js.
 */

import { TerraDraw } from 'terra-draw'
import { TerraDrawMapLibreGLAdapter } from 'terra-draw-maplibre-gl-adapter'
import { TerraDrawPolygonMode, TerraDrawSelectMode } from 'terra-draw'
import { getMap } from './base.js'
import { addGeofenceToMap } from './geofences.js'
import { operationStore } from '../store.js'

const API_BASE = '/api'

let _draw      = null
let _drawToken = null

// ---------------------------------------------------------------------------
// Public API
// ---------------------------------------------------------------------------

/**
 * Initialise the terra-draw polygon tool and wire it to #btn-draw-geofence.
 *
 * @param {string|null} token — JWT for POST /geofences
 */
export function initDrawTool(token) {
  _drawToken = token

  const btn = document.getElementById('btn-draw-geofence')
  if (!btn) return

  // Lazy-initialise terra-draw on first button press
  btn.addEventListener('click', () => {
    if (!_draw) _createDraw()

    const isDrawing = btn.classList.contains('active')
    if (isDrawing) {
      _stopDraw()
    } else {
      _startDraw()
    }
  })
}

// ---------------------------------------------------------------------------
// Internal draw lifecycle
// ---------------------------------------------------------------------------
function _createDraw() {
  const map = getMap()

  _draw = new TerraDraw({
    adapter: new TerraDrawMapLibreGLAdapter({ map }),
    modes: [
      new TerraDrawPolygonMode({
        styles: {
          fillColor:    '#c0392b',
          fillOpacity:  0.25,
          outlineColor: '#c0392b',
          outlineWidth: 2,
        },
        pointerDistance: 15,
      }),
      new TerraDrawSelectMode(),
    ],
  })

  _draw.on('finish', (id) => { _onPolygonFinished(id) })
  _draw.start()
}

function _startDraw() {
  if (!_draw) return
  _draw.setMode('polygon')
  const btn = document.getElementById('btn-draw-geofence')
  btn.classList.add('active')
  btn.title       = 'Cancel drawing (click to stop)'
  btn.textContent = '✕'
}

function _stopDraw() {
  if (!_draw) return
  _draw.setMode('static')
  const btn = document.getElementById('btn-draw-geofence')
  btn.classList.remove('active')
  btn.title       = 'Draw new geofence polygon'
  btn.textContent = '＋'
}

async function _onPolygonFinished(featureId) {
  _stopDraw()

  const snapshot = _draw.getSnapshot()
  const feature  = snapshot.find(f => f.id === featureId)
  if (!feature || feature.geometry.type !== 'Polygon') return

  const coordinates = feature.geometry.coordinates[0]

  // Prompt for metadata (modal UX planned for 2C — prompt is synchronous for now)
  const name = prompt('Geofence name:', 'NEW-ZONE')?.trim()
  if (!name) {
    _draw.removeFeatures([featureId])
    return
  }

  const zoneType = prompt(
    'Zone type (exclusion / permissive / observation / staging):',
    'exclusion',
  )?.trim()?.toLowerCase()

  if (!zoneType || !['exclusion', 'permissive', 'observation', 'staging'].includes(zoneType)) {
    alert('Invalid zone type. Polygon discarded.')
    _draw.removeFeatures([featureId])
    return
  }

  // Remove terra-draw temporary feature — addGeofenceToMap adds the real GeoJSON
  _draw.removeFeatures([featureId])

  // Prompt: operation association — explicit, not silent
  // If any active/planning operation exists, offer to link the geofence.
  const liveOps = Object.values(operationStore)
    .filter(o => o.status === 'active' || o.status === 'planning')

  let operationId = null
  if (liveOps.length > 0) {
    const opList = liveOps.map((o, i) => `${i + 1}. ${o.code} — ${o.name} [${o.status}]`).join('\n')
    const pick = prompt(
      `Associate with an operation?\n${opList}\n\nEnter number (1–${liveOps.length}) or leave blank to skip:`,
      '',
    )?.trim()
    const idx = parseInt(pick, 10) - 1
    if (!isNaN(idx) && idx >= 0 && idx < liveOps.length) {
      operationId = liveOps[idx].id
    }
  }

  try {
    const res = await fetch(`${API_BASE}/geofences`, {
      method:  'POST',
      headers: {
        'Authorization': `Bearer ${_drawToken}`,
        'Content-Type':  'application/json',
      },
      body: JSON.stringify({
        name,
        zone_type:    zoneType,
        coordinates,
        operation_id: operationId,
      }),
    })

    if (!res.ok) {
      const err = await res.json().catch(() => ({}))
      console.error('[geofence] POST failed:', res.status, err)
      alert(`Failed to save geofence: ${err.detail ?? res.statusText}`)
      return
    }

    const geofence = await res.json()
    addGeofenceToMap(geofence)   // → geofences.js (one-directional)
    console.info('[geofence] Created:', geofence.name, geofence.id,
      operationId ? `linked to op ${operationId}` : '(unlinked)')
  } catch (e) {
    console.error('[geofence] POST error:', e.message)
    alert('Network error — geofence not saved.')
  }
}
