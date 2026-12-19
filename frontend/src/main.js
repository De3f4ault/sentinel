/**
 * SENTINEL C2 — Application Entry Point
 *
 * Boot sequence:
 *   1. Fonts (bundled — no CDN, air-gap safe)
 *   2. MapLibre CSS (bundled via npm)
 *   3. Design system (tokens → base → components)
 *   4. UTC clock
 *   5. Map init — creates singleton, available via getMap() everywhere
 *   6. Terrain + hillshade + sky
 *   7. Satellite imagery
 *   8. UI controls + tactical palette + GADM boundary layers
 *   9. Asset layer (REST initial load)
 *  10. Geofence layer (REST initial load — must complete before WS opens)
 *  11. WebSocket handlers registered, socket opened
 *  12. Draw tool wired
 *  13. Stub layers initialised (operations, threats, routes)
 */

import '@fontsource-variable/dm-sans'
import '@fontsource-variable/jetbrains-mono'

// ── MapLibre CSS ───────────────────────────────────────────────────────────
import 'maplibre-gl/dist/maplibre-gl.css'

// ── Design system ─────────────────────────────────────────────────────────
import './styles/index.css'

// ── Map modules ───────────────────────────────────────────────────────────
import { initMap, wireRecentre }                            from './map/base.js'
import { addTerrainLayers, addSatelliteLayer,
         wireBasemapToggle }                                from './map/terrain.js'
import { applyTacticalPalette }                             from './map/palette.js'
import { loadBoundaryLayers }                               from './map/boundaries.js'
import { initAssetLayer, updateAssetPosition }              from './map/assets.js'
import { initGeofenceLayer, handleBreachAlert }             from './map/geofences.js'
import { initDrawTool }                                     from './map/draw.js'
import { initOperationsLayer, handleOperationUpdate }       from './map/operations.js'
import { initRoutesLayer, handleRouteUpdate }               from './map/routes.js'
import { initThreatLayer, handleThreatEvent }               from './map/threats.js'

// ── Core modules ──────────────────────────────────────────────────────────
import { startClock }                                       from './clock.js'
import { openSocket, onMessage }                            from './ws.js'
import { getBootToken, showLoginModal, logout,
         getTokenDisplayName, getTokenRole,
         getTokenClearance }                                from './auth.js'
import { initSidebarPanels }                               from './sidebar.js'

// ---------------------------------------------------------------------------
// Boot sequence
// ---------------------------------------------------------------------------
document.addEventListener('DOMContentLoaded', () => {
  // 4. UTC clock (always running)
  startClock()

  // Wire sidebar panel collapse — no auth dependency, runs immediately
  initSidebarPanels()

  // 5. Map — creates singleton, always init so the canvas exists
  const map = initMap()

  // ------------------------------------------------------------------
  // Auth gate — boot the rest only after a valid JWT is available
  // ------------------------------------------------------------------
  function bootWithToken(token) {
    // Show user info in header
    const userDiv = document.getElementById('hdr-user')
    const nameEl  = document.getElementById('hdr-username')
    const clrEl   = document.getElementById('hdr-clearance')
    if (userDiv) userDiv.style.display = 'flex'
    if (nameEl)  nameEl.textContent  = getTokenDisplayName(token)
    if (clrEl)   clrEl.textContent   = getTokenClearance(token)

    // Logout button
    const logoutBtn = document.getElementById('hdr-logout')
    if (logoutBtn) logoutBtn.addEventListener('click', logout)

    map.on('load', async () => {
      // ── Anchor layers — injected first to establish invariant layer ordering
      // These empty layers (opacity 0) act as stable beforeId insertion points
      // for all operational layers regardless of async load order.
      //
      // COP stack order (bottom → top):
      //   terrain → satellite → basemap vector →
      //   [above-satellite] → threat-heat/buffers → [above-threat] →
      //   geofences → [above-geofences] → assets → routes →
      //   [above-assets] → labels/symbols → [above-labels]
      ;[
        'anchor-above-satellite',  // above sat imagery, below threat layer
        'anchor-above-threat',     // above threat heat/buffers, below geofences
        'anchor-above-geofences',  // above geofences, below assets
        'anchor-above-assets',     // above assets, below labels
        'anchor-above-labels',     // absolute top
      ].forEach(id => {
        if (!map.getLayer(id)) {
          map.addLayer({ id, type: 'background', paint: { 'background-opacity': 0 } })
        }
      })

      // 6. Terrain: 3D elevation + hillshade + sky
      addTerrainLayers()

      // 7. Satellite imagery
      addSatelliteLayer()

      // 8. UI controls + tactical palette + GADM boundary layers
      wireRecentre()
      wireBasemapToggle()
      await loadBoundaryLayers()
      // Apply our dark tactical palette over Stadia's layer structure.
      // Stadia uses OpenMapTiles schema — layer IDs match the regex patterns in palette.js.
      applyTacticalPalette()

      // 9. Asset layer
      await initAssetLayer(token)

      // 10. Geofence overlay — MUST complete before openSocket()
      await initGeofenceLayer(token)

      // 11. Operational layers
      await initOperationsLayer(token)
      await initRoutesLayer(map, token)
      await initThreatLayer(token)

      // 12. WebSocket — register handlers BEFORE opening socket
      onMessage('live_position',    updateAssetPosition)
      onMessage('breach_alert',     handleBreachAlert)
      onMessage('operation_update', handleOperationUpdate)
      onMessage('route_update',     handleRouteUpdate)
      onMessage('threat_event',     handleThreatEvent)
      openSocket()

      // 13. Draw tool
      initDrawTool(token)

      console.info('[SENTINEL] Boot complete. Horn of Africa theatre active.')
    })

    map.on('error', (e) => {
      const msg    = e?.error?.message ?? e?.error ?? ''
      const status = e?.error?.status  ?? 0
      const isFetch = typeof msg === 'string' && (
        msg.includes('NetworkError') ||
        msg.includes('fetch') ||
        msg.includes('Failed to fetch') ||
        msg.includes('Load failed') ||
        status === 404 ||
        status === 0
      )
      if (isFetch) {
        console.debug('[map] Network fetch error (air-gap expected):', msg || status)
        return
      }
      console.error('[SENTINEL] Map error:', e.error)
      setStatus('offline', 'MAP ERROR')
    })
  }

  // Try to get a boot token immediately (dev JWT or stored session)
  const existingToken = getBootToken()
  if (existingToken) {
    // Already authenticated — boot straight into the map
    bootWithToken(existingToken)
  } else {
    // No token — show login modal, boot after successful auth
    showLoginModal((token) => bootWithToken(token))
  }
})

// ---------------------------------------------------------------------------
// Exported status setter — used by ws.js to update the header indicator
// ---------------------------------------------------------------------------
export function setStatus(state, label) {
  const dot = document.getElementById('status-dot')
  const lbl = document.getElementById('status-label')
  if (!dot || !lbl) return
  dot.className   = `status-dot ${state}`
  lbl.textContent = label
}
