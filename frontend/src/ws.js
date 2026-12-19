/**
 * SENTINEL C2 — WebSocket Client
 *
 * Pure transport layer — receives messages, dispatches to registered handlers.
 * Does NOT import from any map/* module. Map modules register their handlers
 * at boot time in main.js via onMessage().
 *
 * Message types:
 *   live_position    — real-time asset GPS update        (handler: map/assets.js)
 *   breach_alert     — geofence breach event             (handler: map/geofences.js)
 *   operation_update — operation status/AO change        (handler: map/operations.js, 2C)
 *   route_invalidated— route no longer safe              (handler: map/routes.js, 2D)
 *   threat_event     — ACLED threat proximity alert      (handler: map/threats.js, Phase 3)
 *   heartbeat        — keep-alive, no handler required
 *
 * Status indicator states:
 *   connecting  — socket open attempt in progress
 *   connected   — socket open and receiving messages
 *   offline     — socket closed, backoff timer running
 *   auth        — permanent auth failure, reconnect suppressed
 */

import { setStatus } from './main.js'

// ---------------------------------------------------------------------------
// Handler registry — map modules register here at boot time via onMessage()
// ---------------------------------------------------------------------------
const _handlers = {
  live_position:     null,   // (msg) => void
  breach_alert:      null,   // (msg) => void
  operation_update:  null,   // (msg) => void  — 2C
  route_invalidated: null,   // (msg) => void  — 2D
  threat_event:      null,   // (msg) => void  — Phase 3
}

/** Register a handler for a WebSocket message type. */
export function onMessage(type, fn) {
  _handlers[type] = fn
}

// ---------------------------------------------------------------------------
// Auth token — set by login flow or from dev env
// ---------------------------------------------------------------------------
let _token = import.meta.env.VITE_DEV_JWT ?? null

/** Update the JWT (called after successful login). */
export function setAuthToken(token) {
  _token = token
}

// ---------------------------------------------------------------------------
// Connection
// ---------------------------------------------------------------------------
const _WS_BASE   = `${location.protocol === 'https:' ? 'wss' : 'ws'}://${location.host}/ws/alerts`
const MAX_DELAY  = 30_000   // ms
const BASE_DELAY = 2_000    // ms

// Close codes 4001/4003 are permanent auth failures — do not reconnect
const AUTH_CLOSE_CODES = new Set([4001, 4003])

let _socket = null
let _delay  = BASE_DELAY

export function openSocket() {
  if (!_token) {
    console.info('[ws] No token — WebSocket deferred until login.')
    setStatus('offline', 'AUTH REQUIRED')
    return
  }

  setStatus('connecting', 'CONNECTING')
  const url = `${_WS_BASE}?token=${_token}`

  try {
    _socket = new WebSocket(url)
  } catch (err) {
    console.warn('[ws] Could not construct WebSocket:', err.message)
    _scheduleReconnect()
    return
  }

  _socket.addEventListener('open', () => {
    _delay = BASE_DELAY
    setStatus('connected', 'CONNECTED')
    console.info('[ws] Connected to SENTINEL API')
  })

  _socket.addEventListener('message', (ev) => { _dispatch(ev.data) })

  _socket.addEventListener('close', (ev) => {
    if (AUTH_CLOSE_CODES.has(ev.code)) {
      console.warn(`[ws] Auth failure (code=${ev.code}). Clear token and retry after login.`)
      setStatus('offline', 'AUTH REQUIRED')
      _token = null
      return
    }
    console.warn(`[ws] Closed (code=${ev.code}). Reconnecting in ${_delay / 1000}s`)
    setStatus('offline', 'RECONNECTING')
    _scheduleReconnect()
  })

  _socket.addEventListener('error', () => { setStatus('offline', 'OFFLINE') })
}

function _scheduleReconnect() {
  setTimeout(() => openSocket(), _delay)
  _delay = Math.min(_delay * 2, MAX_DELAY)
}

// ---------------------------------------------------------------------------
// Message dispatcher
// ---------------------------------------------------------------------------
function _dispatch(raw) {
  let msg
  try { msg = JSON.parse(raw) } catch { return }

  if (msg.type === 'heartbeat') return

  const handler = _handlers[msg.type]
  if (handler) {
    handler(msg)
  } else {
    console.warn('[ws] No handler registered for type:', msg.type)
  }
}
