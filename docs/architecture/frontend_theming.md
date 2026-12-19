# SENTINEL Frontend — Theming Architecture

## Purpose

This document defines the two-layer CSS token system and the dual map colour access mechanism. It is mandatory reading before writing any component that involves colour, typography, or map layer styling.

---

## Layer 1: Primitives (`styles/tokens/primitives.css`)

Raw values. No semantic meaning. Scoped to `:root` with no theme selector — always available. Never referenced directly in components.

```css
/* ✓ Correct — defining a primitive */
:root {
  --primitive-accent-primary: #0ea5c4;
}

/* ✗ Wrong — using a primitive in a component */
.my-button { color: var(--primitive-accent-primary); }
```

## Layer 2: Semantics (`styles/tokens/semantic.css`)

Purpose-driven names mapped to primitives. Applied only when `html[data-theme="sentinel-dark"]`. Components reference only these tokens.

```css
/* ✓ Correct — component using semantic token */
.my-button { color: var(--color-interactive); }
```

Adding a new token: add its mapping in `semantic.css`, never add hex values.

---

## `data-theme` Lifecycle

| Event | Who sets it | How |
|---|---|---|
| Initial load | `index.html` | `<html data-theme="sentinel-dark">` (hardcoded default) |
| Login | `auth.js` | `document.documentElement.setAttribute('data-theme', jwt.display_mode)` |
| Commander override (mid-session) | `ws.js` `_dispatch()` | WebSocket `system_config` event payload |

### WebSocket mid-session switch (Phase 2):

```javascript
// ws.js — inside _dispatch(data)
case 'system_config':
  if (payload.display_mode) {
    document.documentElement.setAttribute('data-theme', payload.display_mode)
    console.info(`[ws] Display mode → ${payload.display_mode}`)
  }
  break
```

This propagates to every CSS rule scoped by `[data-theme]` simultaneously. No component re-renders required.

---

## Map Colour Access — Two Mechanisms

This is the most critical distinction in the theming system. **CSS custom properties work differently inside MapLibre than in regular CSS.**

### Mechanism A: Base Style JSON (static)

The MapLibre style loaded at initialisation (`BASEMAP_STYLE` in `map.js`) is a JSON document fetched over HTTP and parsed by the GL engine. The GL engine does not have access to the browser's CSSOM. CSS variables **do not resolve** inside this JSON.

```json
// ✗ This does NOT work in the base style JSON:
{ "paint": { "line-color": "var(--color-map-boundary)" } }
```

For now, the base style JSON uses hardcoded values matching the primitive palette. When the Vite style-generation plugin is built (Phase 1.5, planned), it will read `primitives.css` at build time and inject resolved values into the style template.

### Mechanism B: Dynamically-Added Layers (runtime)

Layers added via `map.addLayer(...)` from JavaScript (GADM boundaries, geofences, threat zones, asset markers) can read CSS variables at the moment of the call using `getComputedStyle`:

```javascript
// map.js — readToken() helper
function readToken(name) {
  return getComputedStyle(document.documentElement)
    .getPropertyValue(name)
    .trim()
}

// Usage when adding a layer:
map.addLayer({
  id: 'geofence-line',
  type: 'line',
  source: 'geofences',
  paint: {
    'line-color': readToken('--color-map-geofence-border'),
    'line-width': 2,
  }
})
```

`readToken()` reads the computed value **at call time**. If the theme changes mid-session (e.g., commander triggers night mode), dynamically-added layers do **not** automatically update — their paint values were baked in at `addLayer()` time.

### Handling mid-session theme switches for map layers

When the WebSocket delivers a `display_mode` change, the handler must:
1. Set `data-theme` on `html`
2. Re-read all relevant tokens
3. Call `map.setPaintProperty(layerId, propertyName, newValue)` for each dynamic layer

This is intentional — MapLibre manages its own render state and does not observe the CSSOM. The Phase 2 WebSocket handler will include this step.

---

## MIL-STD-2525D Colour Lock

See `styles/tokens/README.md` for the full table. Summary:

- `--color-asset-friendly` (`#1e6bbd`) — NATO blue — **reserved for friendly force markers only**
- `--color-asset-hostile` (`#c0392b`) — reserved for hostile/enemy
- `--color-asset-neutral` (`#27a065`) — reserved for neutral parties
- `--color-asset-unknown` (`#c9941a`) — reserved for unknown/pending

These must not appear in UI chrome. The UI accent is `--color-interactive` (`#0ea5c4` teal), deliberately offset from all four identity colours.

Map boundary outlines use `--color-map-boundary` (neutral blue-grey, `rgba(160, 185, 210, 0.65)`) and `--color-map-boundary-strong` — neither of which is close to the identity palette.

---

## Adding a Theme

1. Create `styles/tokens/themes/sentinel-night.css`
2. Selector: `:root[data-theme="sentinel-night"]`
3. Only override tokens that differ from `sentinel-dark`
4. Import in `styles/index.css` after `semantic.css`
5. Add `sentinel-night` to the valid `display_mode` values in the WebSocket event schema
