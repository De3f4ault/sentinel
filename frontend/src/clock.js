/**
 * UTC Clock — updates the header time display every second.
 */
export function startClock() {
  const el = document.getElementById('hdr-time')
  if (!el) return

  function tick() {
    const now = new Date()
    el.textContent = now.toUTCString().slice(17, 25) + 'Z'
  }

  tick()
  setInterval(tick, 1000)
}
