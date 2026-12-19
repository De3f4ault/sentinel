/**
 * SENTINEL C2 — Authentication Module
 *
 * Handles:
 *   - Login form submission → POST /api/auth/login
 *   - JWT storage in sessionStorage (tab-scoped, cleared on close)
 *   - Dev mode auto-login via VITE_DEV_JWT
 *   - Token expiry detection
 *   - Logout (clear token + reload)
 *
 * Integration with main.js:
 *   Call getBootToken() first. If it returns a token, boot immediately.
 *   If null, show the login modal via showLoginModal(onSuccess).
 *   onSuccess receives the JWT and triggers the map boot sequence.
 *
 * Integration with ws.js:
 *   ws.js already reads _token from setAuthToken(). After login, call
 *   setAuthToken(token) from ws.js to wire the WS connection.
 */

import { setAuthToken } from './ws.js'

const _STORAGE_KEY = 'sentinel_jwt'
const _API_BASE    = '/api'

// ---------------------------------------------------------------------------
// Token management
// ---------------------------------------------------------------------------

/** Store JWT in sessionStorage (tab-scoped). */
export function storeToken(token) {
  sessionStorage.setItem(_STORAGE_KEY, token)
  setAuthToken(token)
}

/** Clear stored JWT and disconnect. */
export function clearToken() {
  sessionStorage.removeItem(_STORAGE_KEY)
  setAuthToken(null)
}

/**
 * Return a valid token for booting, or null if login is required.
 *
 * Priority:
 *   1. VITE_DEV_JWT (dev mode) — always wins so env updates are instant
 *   2. sessionStorage — real login session (production / no dev JWT)
 */
export function getBootToken() {
  // Dev mode — VITE_DEV_JWT always takes priority.
  // This prevents stale sessionStorage tokens from blocking env var updates
  // after a JWT regeneration (docker exec sentinel-api python3 .../gen_dev_jwt.py).
  const devJwt = import.meta.env.VITE_DEV_JWT
  if (devJwt && !_isExpired(devJwt)) {
    storeToken(devJwt)
    return devJwt
  }

  // Production / login-form flow — use sessionStorage token
  const stored = sessionStorage.getItem(_STORAGE_KEY)
  if (stored && !_isExpired(stored)) {
    setAuthToken(stored)
    return stored
  }

  return null
}

/** Decode JWT payload without verification (client-side only). */
function _decodePayload(token) {
  try {
    const b64 = token.split('.')[1].replace(/-/g, '+').replace(/_/g, '/')
    return JSON.parse(atob(b64))
  } catch {
    return null
  }
}

/** Return true if token is expired or malformed. */
function _isExpired(token) {
  const payload = _decodePayload(token)
  if (!payload?.exp) return true
  return Date.now() / 1000 > payload.exp
}

/** Extract display name from token payload for the header. */
export function getTokenDisplayName(token) {
  const payload = _decodePayload(token)
  // Prefer explicit display_name claim (set on dev JWT and login response)
  return payload?.display_name ?? payload?.sub ?? 'Commander'
}

export function getTokenRole(token) {
  const payload = _decodePayload(token)
  return payload?.role ?? ''
}

export function getTokenClearance(token) {
  const payload = _decodePayload(token)
  return payload?.clearance ?? ''
}

// ---------------------------------------------------------------------------
// Login API call
// ---------------------------------------------------------------------------

/**
 * POST /api/auth/login → { access_token, display_name, role, ... }
 * Throws on network error or non-200 response.
 */
async function _apiLogin(email, password) {
  const res = await fetch(`${_API_BASE}/auth/login`, {
    method:  'POST',
    headers: { 'Content-Type': 'application/json' },
    body:    JSON.stringify({ email, password }),
  })

  if (res.status === 401) throw new Error('Invalid email or password.')
  if (res.status === 403) throw new Error('Account is disabled.')
  if (!res.ok) throw new Error(`Server error (${res.status}). Please try again.`)

  return res.json()
}

// ---------------------------------------------------------------------------
// Login modal UI
// ---------------------------------------------------------------------------

/**
 * Show the login modal. Blocks the map UI until successful authentication.
 *
 * @param {function(token: string, displayName: string): void} onSuccess
 */
export function showLoginModal(onSuccess) {
  const overlay = document.getElementById('login-overlay')
  const form    = document.getElementById('login-form')
  const errEl   = document.getElementById('login-error')
  const emailEl = document.getElementById('login-email')
  const passEl  = document.getElementById('login-password')
  const btnEl   = document.getElementById('login-submit')

  if (!overlay || !form) {
    console.error('[auth] Login overlay not found in DOM')
    return
  }

  // Show overlay
  overlay.classList.add('visible')
  emailEl.focus()

  form.addEventListener('submit', async (e) => {
    e.preventDefault()
    errEl.textContent = ''
    btnEl.disabled    = true
    btnEl.textContent = 'AUTHENTICATING…'

    const email    = emailEl.value.trim()
    const password = passEl.value

    try {
      const data = await _apiLogin(email, password)
      storeToken(data.access_token)

      // Update header display name + clearance
      const nameEl = document.getElementById('hdr-username')
      const clrEl  = document.getElementById('hdr-clearance')
      if (nameEl) nameEl.textContent = data.display_name
      if (clrEl)  clrEl.textContent  = data.clearance ?? ''

      // Hide modal with fade-out
      overlay.classList.remove('visible')
      overlay.classList.add('dismissing')
      setTimeout(() => { overlay.style.display = 'none' }, 350)

      onSuccess(data.access_token, data.display_name)
    } catch (err) {
      errEl.textContent = err.message
      btnEl.disabled    = false
      btnEl.textContent = 'AUTHENTICATE'
      passEl.value      = ''
      passEl.focus()
    }
  })
}

// ---------------------------------------------------------------------------
// Logout
// ---------------------------------------------------------------------------

export function logout() {
  clearToken()
  sessionStorage.clear()
  window.location.reload()
}
