/**
 * SENTINEL C2 — Sidebar Panel Collapse / Expand + Show/Hide
 *
 * Sidebar is a floating panel overlaying the map (Felt-style).
 * Each section uses .fp-hdr / .fp-body for collapse.
 * The #sidebar-toggle button shows/hides the whole panel.
 *
 * Called once from main.js after DOMContentLoaded.
 * No dependencies on map or auth modules.
 */

const _STORAGE_PREFIX = 'sentinel_panel_'

function _isCollapsed(id) {
  return sessionStorage.getItem(`${_STORAGE_PREFIX}${id}`) === 'collapsed'
}

function _setCollapsed(id, collapsed) {
  sessionStorage.setItem(`${_STORAGE_PREFIX}${id}`, collapsed ? 'collapsed' : 'expanded')
}

/** Wire a single section header to collapse its .fp-body sibling. */
function _wireSection(hdr, id, body) {
  // Chevron indicator
  const chevron = document.createElement('span')
  chevron.className   = 'panel-chevron'
  chevron.textContent = '▾'
  chevron.setAttribute('aria-hidden', 'true')

  const actionBtn = hdr.querySelector('.panel-action-btn, .route-pick-controls')
  if (actionBtn) hdr.insertBefore(chevron, actionBtn)
  else           hdr.appendChild(chevron)

  // Restore stored state
  if (_isCollapsed(id)) {
    body.classList.add('panel-collapsed')
    chevron.classList.add('panel-chevron--collapsed')
  }

  hdr.style.cursor = 'pointer'
  hdr.setAttribute('role', 'button')
  hdr.setAttribute('tabindex', '0')

  hdr.addEventListener('click', (e) => {
    if (e.target.closest('.panel-action-btn, .route-pick-controls')) return
    const collapsed = body.classList.toggle('panel-collapsed')
    chevron.classList.toggle('panel-chevron--collapsed', collapsed)
    _setCollapsed(id, collapsed)
  })

  hdr.addEventListener('keydown', (e) => {
    if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); hdr.click() }
  })
}

/**
 * Initialise sidebar.
 * Call once from main.js after DOMContentLoaded.
 */
export function initSidebarPanels() {
  const sidebar = document.getElementById('sidebar')
  const toggle  = document.getElementById('sidebar-toggle')

  // ── Sidebar show/hide ──────────────────────────────────────────────────
  const isHidden = sessionStorage.getItem('sentinel_sidebar') === 'hidden'
  if (isHidden && sidebar) {
    sidebar.classList.add('collapsed')
    toggle?.classList.remove('open')
  } else {
    toggle?.classList.add('open')
  }

  toggle?.addEventListener('click', () => {
    const collapsed = sidebar?.classList.toggle('collapsed')
    toggle.classList.toggle('open', !collapsed)
    sessionStorage.setItem('sentinel_sidebar', collapsed ? 'hidden' : 'visible')
  })

  // ── Per-section collapse ───────────────────────────────────────────────
  const sections = document.querySelectorAll('#sidebar-inner .fp-section')
  let wired = 0
  sections.forEach((section, idx) => {
    const hdr  = section.querySelector('.fp-hdr, .panel-hdr')
    const body = section.querySelector('.fp-body')
    if (!hdr || !body) return
    const id = hdr.textContent.trim().split(' ')[0].toLowerCase().replace(/\W/g, '') || `panel${idx}`
    _wireSection(hdr, id, body)
    wired++
  })

  console.info(`[sidebar] ${wired} section(s) wired`)
}
