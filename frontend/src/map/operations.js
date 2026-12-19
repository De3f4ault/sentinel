/**
 * SENTINEL C2 — Operations Layer (Phase 2C)
 *
 * Responsibilities:
 *   - initOperationsLayer(token)     — REST load → AO boundary overlay + sidebar panel
 *   - addOperationToMap(op)          — add a single operation's AO polygon to the map
 *   - removeOperationFromMap(id)     — remove AO polygon when cancelled/completed
 *   - handleOperationUpdate(msg)     — WS operation_update → status/AO/asset dispatch
 *
 * Map layers (per operation):
 *   ao-fill-{id}    — translucent fill, type-specific colour
 *   ao-stroke-{id}  — border line, type-specific dash pattern
 *   ao-label-{id}   — centroid label with operation code
 *
 * Operation type → colour mapping:
 *   patrol      → #1e6bbd (friendly blue)   dashed border
 *   observation → #27a065 (neutral green)   dotted border
 *   cordon      → #f59e0b (warning amber)   solid border
 *   transit     → #1e6bbd (friendly blue)   dotted border
 *   isr         → #0e9baf (teal/accent)     dashed border
 *   qrf         → #e53935 (critical red)    solid border
 *   logistics   → #6b7c8d (muted grey)      dotted border
 *   checkpoint  → #f59e0b (warning amber)   dashed border
 *   humanitarian→ #27a065 (neutral green)   solid border
 *   other       → #6b7c8d (muted grey)      dashed border
 *
 * All colours resolved from CSS tokens at call time via readToken().
 * MapLibre layers require concrete hex values (no CSS variables).
 *
 * Dependencies:
 *   map/base.js    → getMap()
 *   map/palette.js → readToken()
 *   store.js       → operationStore
 */

import { getMap } from './base.js'
import { readToken } from './palette.js'
import { operationStore } from '../store.js'
import { setActiveOperationFilter } from './geofences.js'
import { loadOperationRoutes } from './routes.js'

const API_BASE = '/api'

// ---------------------------------------------------------------------------
// Type → visual style mapping
// The const object is the single source of truth for the map renderer and
// the sidebar badge. Edit here; both update automatically.
//
// border: 'solid' | 'dashed' | 'dotted'
//   → MapLibre line-dasharray values:
//     solid   [1]          (no gaps)
//     dashed  [4, 3]       (4px on, 3px off)
//     dotted  [1, 3]       (1px on, 3px off)
// ---------------------------------------------------------------------------
export const OP_TYPE_STYLE = {
  patrol:       { token: '--color-asset-friendly',  hex: '#1e6bbd', border: 'dashed' },
  observation:  { token: '--color-asset-neutral',   hex: '#27a065', border: 'dotted' },
  cordon:       { token: '--color-status-warning',  hex: '#f59e0b', border: 'solid'  },
  transit:      { token: '--color-asset-friendly',  hex: '#1e6bbd', border: 'dotted' },
  isr:          { token: '--color-accent-teal',     hex: '#0e9baf', border: 'dashed' },
  qrf:          { token: '--color-status-critical', hex: '#e53935', border: 'solid'  },
  logistics:    { token: '--color-text-muted',      hex: '#6b7c8d', border: 'dotted' },
  checkpoint:   { token: '--color-status-warning',  hex: '#f59e0b', border: 'dashed' },
  humanitarian: { token: '--color-asset-neutral',   hex: '#27a065', border: 'solid'  },
  other:        { token: '--color-text-muted',      hex: '#6b7c8d', border: 'dashed' },
}

const DASH = {
  solid:  [1],
  dashed: [4, 3],
  dotted: [1, 3],
}

// Status ranks that indicate a live operation (render AO on map)
const ACTIVE_STATUSES = new Set(['planning', 'active'])

// ---------------------------------------------------------------------------
// Colour resolver — reads CSS token at call time, falls back to stored hex
// ---------------------------------------------------------------------------
function resolveColour(type) {
  const style = OP_TYPE_STYLE[type] ?? OP_TYPE_STYLE.other
  const fromToken = readToken(style.token)
  return fromToken || style.hex
}

// ---------------------------------------------------------------------------
// Source / layer ID namespacing
// ---------------------------------------------------------------------------
const sourceId  = (id) => `ao-source-${id}`
const fillId    = (id) => `ao-fill-${id}`
const strokeId  = (id) => `ao-stroke-${id}`
const labelId   = (id) => `ao-label-${id}`

// ---------------------------------------------------------------------------
// Add one operation's AO polygon to the map
// Safe to call multiple times — checks for existing source first.
// ---------------------------------------------------------------------------
export function addOperationToMap(op) {
  if (!op.area_of_ops) return   // no boundary set yet — sidebar only

  const map    = getMap()
  const sid    = sourceId(op.id)
  const colour = resolveColour(op.type)
  const style  = OP_TYPE_STYLE[op.type] ?? OP_TYPE_STYLE.other
  const dash   = DASH[style.border]

  // Remove stale layers/source if present (re-render on boundary_updated)
  _removeMapLayers(op.id)

  map.addSource(sid, {
    type: 'geojson',
    data: {
      type: 'Feature',
      properties: {
        id:     op.id,
        name:   op.name,
        code:   op.code,
        type:   op.type,
        status: op.status,
      },
      geometry: op.area_of_ops,
    },
  })

  // Fill — translucent, type-specific colour
  map.addLayer({
    id:     fillId(op.id),
    type:   'fill',
    source: sid,
    paint: {
      'fill-color':   colour,
      'fill-opacity': op.status === 'active' ? 0.10 : 0.04,
    },
  })

  // Stroke — border, type-specific dash pattern
  map.addLayer({
    id:     strokeId(op.id),
    type:   'line',
    source: sid,
    paint: {
      'line-color':       colour,
      'line-width':       op.status === 'active' ? 2 : 1,
      'line-opacity':     op.status === 'active' ? 0.85 : 0.45,
      'line-dasharray':   dash,
    },
  })

  // Label — operation code at centroid (symbol layer with text)
  // Uses a point derived from the polygon source's centroid expression.
  map.addLayer({
    id:     labelId(op.id),
    type:   'symbol',
    source: sid,
    layout: {
      'text-field':         ['get', 'code'],
      'text-font':          ['Open Sans Bold', 'Arial Unicode MS Bold'],
      'text-size':          11,
      'text-letter-spacing': 0.1,
      'text-anchor':        'center',
    },
    paint: {
      'text-color':      colour,
      'text-halo-color': '#0d1117',
      'text-halo-width': 1.5,
      'text-opacity':    op.status === 'active' ? 1.0 : 0.55,
    },
  })
}

// ---------------------------------------------------------------------------
// Remove all map layers and source for an operation
// ---------------------------------------------------------------------------
function _removeMapLayers(id) {
  const map = getMap()
  for (const lid of [labelId(id), strokeId(id), fillId(id)]) {
    if (map.getLayer(lid)) map.removeLayer(lid)
  }
  if (map.getSource(sourceId(id))) map.removeSource(sourceId(id))
}

export function removeOperationFromMap(id) {
  _removeMapLayers(id)
}

// ---------------------------------------------------------------------------
// Sidebar rendering
// ---------------------------------------------------------------------------

const STATUS_CLASS = {
  planning:  'op-status--planning',
  active:    'op-status--active',
  completed: 'op-status--completed',
  cancelled: 'op-status--cancelled',
}

function _renderSidebar() {
  const list = document.getElementById('op-list')
  if (!list) return

  const ops = Object.values(operationStore)
  if (ops.length === 0) {
    list.innerHTML = `
      <div class="empty-state">
        <span class="empty-icon">◎</span>
        <p>No active operations</p>
        <p class="empty-sub">Awaiting OPORD</p>
      </div>`
    return
  }

  // Sort: active first, then planning, then terminal
  const RANK = { active: 0, planning: 1, completed: 2, cancelled: 3 }
  ops.sort((a, b) => (RANK[a.status] ?? 9) - (RANK[b.status] ?? 9))

  list.innerHTML = ops.map(op => {
    const style    = OP_TYPE_STYLE[op.type] ?? OP_TYPE_STYLE.other
    const colour   = style.hex
    const stClass  = STATUS_CLASS[op.status] ?? ''
    const aoBadge  = op.area_of_ops
      ? `<span class="op-ao-badge" title="AO boundary set">▣</span>`
      : `<span class="op-ao-badge op-ao-badge--unset" title="No AO boundary">▢</span>`

    const routeBtn = ACTIVE_STATUSES.has(op.status)
      ? `<button class="op-plan-route-btn" data-op-id="${op.id}" title="Plan route for this operation">
           <span class="op-plan-route-icon">⟶</span> PLAN ROUTE
         </button>`
      : ''

    return `
      <div class="op-card" data-op-id="${op.id}" style="--op-colour:${colour}">
        <div class="op-card-header">
          <span class="op-code">${op.code}</span>
          ${aoBadge}
          <span class="op-status ${stClass}">${op.status.toUpperCase()}</span>
        </div>
        <div class="op-card-name">${op.name}</div>
        <div class="op-card-meta">
          <span class="op-type">${op.type}</span>
          <span class="op-assets">${op.asset_count} asset${op.asset_count !== 1 ? 's' : ''}</span>
        </div>
        ${routeBtn}
      </div>`
  }).join('')

  // Click → pan to AO centroid + toggle geofence sidebar filter
  let _selectedOpId = null
  list.querySelectorAll('.op-card[data-op-id]').forEach(card => {
    card.addEventListener('click', () => {
      const opId = card.dataset.opId
      const op   = operationStore[opId]

      if (_selectedOpId === opId) {
        // Deselect — clear route context
        _selectedOpId = null
        window._sentinel_currentOperationId = null
        setActiveOperationFilter(null)
        list.querySelectorAll('.op-card').forEach(c => c.removeAttribute('data-selected'))
      } else {
        // Select — set route context + filter geofences
        _selectedOpId = opId
        window._sentinel_currentOperationId = opId
        setActiveOperationFilter(opId)
        list.querySelectorAll('.op-card').forEach(c => c.removeAttribute('data-selected'))
        card.setAttribute('data-selected', 'true')

        // Load existing routes for this operation
        loadOperationRoutes(opId)

        // Pan to AO centroid if boundary is set
        if (op?.area_of_ops) {
          const map  = getMap()
          const ring = op.area_of_ops.coordinates[0]
          const lon  = ring.reduce((s, c) => s + c[0], 0) / ring.length
          const lat  = ring.reduce((s, c) => s + c[1], 0) / ring.length
          map.flyTo({ center: [lon, lat], zoom: 9, duration: 1200 })
        }
      }
    })
  })

  // PLAN ROUTE button — activates pick tool with this operation's context
  list.querySelectorAll('.op-plan-route-btn').forEach(btn => {
    btn.addEventListener('click', (e) => {
      e.stopPropagation()  // don't trigger card click/deselect
      const opId = btn.dataset.opId
      window._sentinel_currentOperationId = opId

      // Activate the pick tool (same as clicking #route-pick-btn)
      const pickBtn = document.getElementById('route-pick-btn')
      if (pickBtn && !pickBtn.disabled) {
        // If not already active, activate it
        if (!pickBtn.classList.contains('active')) pickBtn.click()
      } else {
        // Fallback: set status text if pick button doesn't exist in DOM yet
        const status = document.getElementById('route-pick-status')
        if (status) status.textContent = 'Click origin point on map'
      }
    })
  })
}

// ---------------------------------------------------------------------------
// Initial load — REST fetch → store → map + sidebar
// ---------------------------------------------------------------------------
export async function initOperationsLayer(token) {
  if (!token) return

  let ops
  try {
    const res = await fetch(`${API_BASE}/operations`, {
      headers: { Authorization: `Bearer ${token}` },
    })
    if (!res.ok) throw new Error(`GET /operations → HTTP ${res.status}`)
    ops = await res.json()
  } catch (err) {
    console.warn('[operations] Failed to load operations:', err.message)
    return
  }

  for (const op of ops) {
    operationStore[op.id] = op
    if (ACTIVE_STATUSES.has(op.status)) {
      addOperationToMap(op)
    }
  }

  _renderSidebar()
  console.info(`[operations] Loaded ${ops.length} operation(s)`)
}

// ---------------------------------------------------------------------------
// WebSocket handler — operation_update
//
// Envelope (from routes/operations.py):
//   { type: 'operation_update', payload: {
//       operation_id, name, status, type, event
//   }}
//
// event values:
//   'status_changed'   — re-fetch op, update store + map opacity/sidebar
//   'boundary_updated' — re-fetch op, re-render AO polygon on map
//   'asset_assigned'   — re-fetch op, update asset_count in sidebar
// ---------------------------------------------------------------------------
export function handleOperationUpdate(msg) {
  const { operation_id, status, event } = msg.payload ?? {}
  if (!operation_id) return

  // All events: re-fetch the full op from the API to stay consistent
  // (status, asset_count, area_of_ops may all change together)
  const token = import.meta.env.VITE_DEV_JWT ?? null
  _refetchAndApply(operation_id, status, event, token)
}

async function _refetchAndApply(id, newStatus, event, token) {
  let op
  try {
    const headers = token ? { Authorization: `Bearer ${token}` } : {}
    const res = await fetch(`${API_BASE}/operations/${id}`, { headers })
    if (!res.ok) {
      // 404 means cancelled/deleted — remove from map and store
      if (res.status === 404) {
        delete operationStore[id]
        removeOperationFromMap(id)
        _renderSidebar()
      }
      return
    }
    op = await res.json()
  } catch (err) {
    console.warn(`[operations] Failed to refetch op ${id}:`, err.message)
    return
  }

  operationStore[id] = op

  // Update map representation based on event
  switch (event) {
    case 'boundary_updated':
      // Remove + re-add to get fresh geometry
      removeOperationFromMap(id)
      if (ACTIVE_STATUSES.has(op.status)) addOperationToMap(op)
      break

    case 'status_changed':
      if (ACTIVE_STATUSES.has(op.status)) {
        // Ensure on map with updated opacity
        removeOperationFromMap(id)
        addOperationToMap(op)
      } else {
        // Terminal status — remove from map, keep in sidebar (greyed)
        removeOperationFromMap(id)
      }
      break

    case 'asset_assigned':
      // Map layer unchanged — only sidebar asset count updates
      break
  }

  _renderSidebar()
  console.debug(`[operations] ${event} → ${id} (${newStatus ?? op.status})`)
}
