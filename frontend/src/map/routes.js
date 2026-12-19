/**
 * SENTINEL — Phase 2D Route Planning Frontend
 *
 * Manages route display, calculation UI, and WS invalidation handling.
 *
 * Map layers:
 *   route-line-{id}  — cyan dashed (active), amber (invalidated), grey (cancelled)
 *
 * WS event handled: route_update
 *   payload.event: 'calculated' | 'invalidated' | 'cancelled'
 *
 * Pick tool: two-click A→B route calculation on the map.
 *   Activated by #route-pick-btn.
 *   Exposes window._sentinel_cancelRoute(id) for popup buttons.
 */

import maplibregl from 'maplibre-gl'

const API_BASE = '/api'

/** Read the dev JWT token — same pattern as operations.js */
const getToken = () => import.meta.env.VITE_DEV_JWT ?? null

// ---------------------------------------------------------------------------
// State
// ---------------------------------------------------------------------------
/** @type {Map<string, object>} routeId → route object */
const _routes = new Map();
let _selectedRouteId = null;
/** @type {maplibregl.Map|null} */
let _map = null;
let _pickingActive = false;
let _fromPoint = null;

// ---------------------------------------------------------------------------
// Style constants
// ---------------------------------------------------------------------------
const ROUTE_STYLE = {
  active:      { lineColor: '#22d3ee', lineWidth: 4, lineDasharray: [3, 2], lineOpacity: 0.9 },
  invalidated: { lineColor: '#f59e0b', lineWidth: 4, lineDasharray: [2, 2], lineOpacity: 1.0 },
  cancelled:   { lineColor: '#6b7280', lineWidth: 3, lineDasharray: [1, 3], lineOpacity: 0.5 },
};

// ---------------------------------------------------------------------------
// Init
// ---------------------------------------------------------------------------
export async function initRoutesLayer(map, token) {
  _map = map;
  _renderSidebar();
  _initPickTool();
}

// ---------------------------------------------------------------------------
// API
// ---------------------------------------------------------------------------
async function _calculateRoute(fromLng, fromLat, toLng, toLat, operationId = null) {
  const token = getToken();
  _showCalculatingState(true);
  try {
    const resp = await fetch(`${API_BASE}/routes/calculate`, {
      method:  'POST',
      headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' },
      body:    JSON.stringify({
        from_lng: fromLng, from_lat: fromLat,
        to_lng:   toLng,   to_lat:   toLat,
        operation_id:  operationId,
        avoid_threats: true,
      }),
    });
    if (!resp.ok) {
      const err = await resp.json().catch(() => ({ detail: resp.statusText }));
      _showRouteError(err.detail || 'Route calculation failed.');
      return null;
    }
    const route = await resp.json();
    _routes.set(route.id, route);
    _addRouteToMap(route);
    _renderSidebar();
    _selectRoute(route.id);
    return route;
  } catch (e) {
    _showRouteError('Network error calculating route.');
    return null;
  } finally {
    _showCalculatingState(false);
  }
}

async function _cancelRoute(routeId) {
  const token = getToken();
  const resp = await fetch(`${API_BASE}/routes/${routeId}`, {
    method: 'DELETE', headers: { Authorization: `Bearer ${token}` },
  });
  if (resp.ok || resp.status === 204) {
    const r = _routes.get(routeId);
    if (r) { r.status = 'cancelled'; _routes.set(routeId, r); }
    _updateRouteMapStyle(routeId, 'cancelled');
    _renderSidebar();
  }
}

export async function loadOperationRoutes(operationId) {
  const token = getToken();
  try {
    const resp = await fetch(`${API_BASE}/operations/${operationId}/routes`, {
      headers: { Authorization: `Bearer ${token}` },
    });
    if (!resp.ok) return;
    const routes = await resp.json();
    for (const r of routes) {
      if (!_routes.has(r.id)) {
        const full = await _fetchRouteGeometry(r.id, token);
        if (full) { _routes.set(full.id, full); _addRouteToMap(full); }
      }
    }
    _renderSidebar();
  } catch (_) { /* best-effort */ }
}

async function _fetchRouteGeometry(routeId, token) {
  try {
    const resp = await fetch(`${API_BASE}/routes/${routeId}`, {
      headers: { Authorization: `Bearer ${token}` },
    });
    return resp.ok ? await resp.json() : null;
  } catch (_) { return null; }
}

// ---------------------------------------------------------------------------
// Map rendering
// ---------------------------------------------------------------------------
function _addRouteToMap(route) {
  if (!_map || !route.geometry) return;
  const sourceId = `route-source-${route.id}`;
  const layerId  = `route-line-${route.id}`;

  if (_map.getSource(sourceId)) {
    _map.getSource(sourceId).setData(route.geometry);
    return;
  }

  _map.addSource(sourceId, { type: 'geojson', data: route.geometry });

  const style = ROUTE_STYLE[route.status] || ROUTE_STYLE.active;
  _map.addLayer({
    id: layerId, type: 'line', source: sourceId,
    layout: { 'line-join': 'round', 'line-cap': 'round' },
    paint: {
      'line-color':     style.lineColor,
      'line-width':     style.lineWidth,
      'line-dasharray': style.lineDasharray,
      'line-opacity':   style.lineOpacity,
    },
  });

  _map.on('click', layerId, (e) => {
    _selectRoute(route.id);
    new maplibregl.Popup({ closeButton: true, maxWidth: '280px' })
      .setLngLat(e.lngLat)
      .setHTML(_buildRoutePopupHTML(_routes.get(route.id) || route))
      .addTo(_map);
  });
  _map.on('mouseenter', layerId, () => { _map.getCanvas().style.cursor = 'pointer'; });
  _map.on('mouseleave', layerId, () => { _map.getCanvas().style.cursor = ''; });
}

function _updateRouteMapStyle(routeId, newStatus) {
  if (!_map) return;
  const layerId = `route-line-${routeId}`;
  const style   = ROUTE_STYLE[newStatus] || ROUTE_STYLE.active;
  if (!_map.getLayer(layerId)) return;
  _map.setPaintProperty(layerId, 'line-color',     style.lineColor);
  _map.setPaintProperty(layerId, 'line-width',     style.lineWidth);
  _map.setPaintProperty(layerId, 'line-dasharray', style.lineDasharray);
  _map.setPaintProperty(layerId, 'line-opacity',   style.lineOpacity);
}

function _buildRoutePopupHTML(r) {
  const dist    = r.distance_km ? `${r.distance_km.toFixed(1)} km` : '—';
  const time    = r.estimated_time_hr
    ? `${Math.floor(r.estimated_time_hr)}h ${Math.round((r.estimated_time_hr % 1) * 60)}m`
    : '—';
  const threats = r.threats_avoided > 0
    ? `<span class="route-popup-threats">${r.threats_avoided} threat zone(s) avoided</span>`
    : `<span class="route-popup-safe">No threat zones on route</span>`;
  return `
    <div class="route-popup">
      <div class="route-popup-header">
        <span class="route-popup-label">ROUTE</span>
        <span class="route-popup-status route-popup-status--${r.status}">${r.status.toUpperCase()}</span>
      </div>
      <div class="route-popup-metrics"><span>${dist}</span><span>${time} est.</span></div>
      <div class="route-popup-threat">${threats}</div>
      ${r.status === 'invalidated'
        ? '<div class="route-popup-warn">⚠ Threat intersects route — recalculate.</div>' : ''}
      ${r.status === 'active'
        ? `<button class="route-popup-cancel" onclick="window._sentinel_cancelRoute('${r.id}')">Cancel route</button>`
        : ''}
    </div>`;
}
window._sentinel_cancelRoute = _cancelRoute;

// ---------------------------------------------------------------------------
// WS handler
// ---------------------------------------------------------------------------
export function handleRouteUpdate(msg) {
  const { route_id, event, status } = msg.payload || {};
  if (!route_id) return;
  const route = _routes.get(route_id);

  if (event === 'calculated') {
    const token = getToken();
    token && _fetchRouteGeometry(route_id, token).then(r => {
      if (r) { _routes.set(r.id, r); _addRouteToMap(r); _renderSidebar(); }
    });
    return;
  }
  if (event === 'invalidated') {
    if (route) { route.status = 'invalidated'; _routes.set(route_id, route); }
    _updateRouteMapStyle(route_id, 'invalidated');
    _flashInvalidatedCard(route_id);
    _renderSidebar();
    _showInvalidationBanner();
    return;
  }
  if (event === 'cancelled') {
    if (route) { route.status = 'cancelled'; _routes.set(route_id, route); }
    _updateRouteMapStyle(route_id, 'cancelled');
    _renderSidebar();
  }
}

// ---------------------------------------------------------------------------
// Pick tool
// ---------------------------------------------------------------------------
function _initPickTool() {
  const btn = document.getElementById('route-pick-btn');
  if (!btn) return;
  btn.addEventListener('click', () => {
    _pickingActive = !_pickingActive;
    _fromPoint = null;
    btn.classList.toggle('active', _pickingActive);
    _map.getCanvas().style.cursor = _pickingActive ? 'crosshair' : '';
    _setPickStatus(_pickingActive ? 'Click origin on map' : '');
  });
  _map.on('click', _onMapPickClick);
}

function _onMapPickClick(e) {
  if (!_pickingActive) return;
  if (!_fromPoint) {
    _fromPoint = { lng: e.lngLat.lng, lat: e.lngLat.lat };
    _setPickStatus('Origin set. Click destination.');
    _addPickMarker('from', _fromPoint);
    return;
  }
  const from = { ..._fromPoint };
  const to   = { lng: e.lngLat.lng, lat: e.lngLat.lat };
  _addPickMarker('to', to);
  _pickingActive = false;
  _fromPoint = null;
  _map.getCanvas().style.cursor = '';
  _setPickStatus('Calculating…');
  const btn = document.getElementById('route-pick-btn');
  if (btn) btn.classList.remove('active');
  const opId = window._sentinel_currentOperationId || null;
  _calculateRoute(from.lng, from.lat, to.lng, to.lat, opId).then(r => {
    _setPickStatus(r ? `${r.distance_km?.toFixed(1)} km` : '');
    _clearPickMarkers();
  });
}

const _pickMarkers = {};
function _addPickMarker(type, point) {
  if (_pickMarkers[type]) _pickMarkers[type].remove();
  const el = document.createElement('div');
  el.className = `route-pick-marker route-pick-marker--${type}`;
  el.textContent = type === 'from' ? 'A' : 'B';
  _pickMarkers[type] = new maplibregl.Marker({ element: el })
    .setLngLat([point.lng, point.lat]).addTo(_map);
}
function _clearPickMarkers() {
  Object.values(_pickMarkers).forEach(m => m?.remove());
  Object.keys(_pickMarkers).forEach(k => delete _pickMarkers[k]);
}
function _setPickStatus(text) {
  const el = document.getElementById('route-pick-status');
  if (el) el.textContent = text;
}

// ---------------------------------------------------------------------------
// Sidebar
// ---------------------------------------------------------------------------
function _renderSidebar() {
  const panel = document.getElementById('routes-panel-list');
  if (!panel) return;
  if (_routes.size === 0) {
    panel.innerHTML = '<p class="routes-empty">No routes. Use the route tool to plan a route.</p>';
    return;
  }
  const sorted = [..._routes.values()].sort(
    (a, b) => new Date(b.calculated_at) - new Date(a.calculated_at)
  );
  panel.innerHTML = sorted.map(r => _buildRouteCardHTML(r)).join('');
  panel.querySelectorAll('.route-card-cancel').forEach(btn => {
    btn.addEventListener('click', e => { e.stopPropagation(); _cancelRoute(btn.dataset.routeId); });
  });
  panel.querySelectorAll('.route-card').forEach(card => {
    card.addEventListener('click', () => _selectRoute(card.dataset.routeId));
  });
}

function _buildRouteCardHTML(r) {
  const dist = r.distance_km ? `${r.distance_km.toFixed(1)} km` : '—';
  const time = r.estimated_time_hr
    ? `${Math.floor(r.estimated_time_hr)}h ${Math.round((r.estimated_time_hr % 1) * 60)}m` : '—';
  const when = new Date(r.calculated_at).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' });
  const sel  = _selectedRouteId === r.id ? 'route-card--selected' : '';
  return `
    <div class="route-card route-card--${r.status} ${sel}" data-route-id="${r.id}">
      <div class="route-card-header">
        <span class="route-card-label">ROUTE</span>
        <span class="route-card-status route-card-status--${r.status}">${r.status.toUpperCase()}</span>
      </div>
      <div class="route-card-metrics">
        <span>${dist}</span><span>${time}</span><span>${when}</span>
      </div>
      ${r.threats_avoided > 0 ? `<div class="route-card-threats">${r.threats_avoided} threat(s) avoided</div>` : ''}
      ${r.status === 'invalidated' ? '<div class="route-card-warn">⚠ Threat intersects route — recalculate</div>' : ''}
      ${r.status === 'active'
        ? `<button class="route-card-cancel" data-route-id="${r.id}">Cancel</button>` : ''}
    </div>`;
}

function _selectRoute(routeId) {
  _selectedRouteId = routeId;
  const r = _routes.get(routeId);
  if (r?.geometry?.coordinates?.length > 0) {
    const coords = r.geometry.coordinates;
    const lngs = coords.map(c => c[0]);
    const lats = coords.map(c => c[1]);
    _map.fitBounds(
      [[Math.min(...lngs), Math.min(...lats)], [Math.max(...lngs), Math.max(...lats)]],
      { padding: 80, maxZoom: 12, duration: 800 }
    );
  }
  _renderSidebar();
}

function _flashInvalidatedCard(routeId) {
  const card = document.querySelector(`.route-card[data-route-id="${routeId}"]`);
  if (!card) return;
  card.classList.add('route-card--flash');
  setTimeout(() => card.classList.remove('route-card--flash'), 2000);
}

function _showInvalidationBanner() {
  const banner = document.getElementById('route-invalidation-banner');
  if (!banner) return;
  banner.textContent = '⚠ A route has been invalidated by a new threat event.';
  banner.classList.add('visible');
  setTimeout(() => banner.classList.remove('visible'), 6000);
}

function _showCalculatingState(loading) {
  const btn = document.getElementById('route-pick-btn');
  if (btn) btn.disabled = loading;
  if (!loading) return;
  _setPickStatus('Calculating route…');
}

function _showRouteError(msg) {
  _setPickStatus(`Error: ${msg}`);
  setTimeout(() => _setPickStatus(''), 5000);
}
