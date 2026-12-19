# SENTINEL Design Token System

## The Rule

**No component ever references a `--primitive-*` token directly.**

If you need a colour, border, or font in a component, find its semantic name in `semantic.css`. If the semantic name doesn't exist, add it there — mapping to a primitive — and use that.

This is not a preference. It is the only way the theme switch works correctly.

---

## Structure

```
tokens/
├── primitives.css   ← raw hex values, nothing else
├── semantic.css     ← purpose names → primitive refs (sentinel-dark theme)
├── README.md        ← you are here
└── themes/
    └── sentinel-night.css  ← full blackout / OLED mode (future)
```

Consumed by `styles/index.css` which imports them in the correct order:
1. primitives (no theme selector, always available)
2. semantic (applies when html[data-theme="sentinel-dark"])
3. base (resets and font-face declarations)

---

## MIL-STD-2525D Identity Colours — LOCKED

| Token | Hex | Meaning |
|---|---|---|
| `--color-asset-friendly` | `#1e6bbd` | Friendly forces (NATO blue) |
| `--color-asset-hostile`  | `#c0392b` | Hostile / enemy |
| `--color-asset-neutral`  | `#27a065` | Neutral parties |
| `--color-asset-unknown`  | `#c9941a` | Unknown / pending |

**These four colours are operationally reserved.** They are used exclusively for asset markers on the map. They must not appear anywhere else in the UI — not as button colours, error states, or accent tones.

If you need to indicate an error state, use `--color-status-critical`. If you need an interactive accent, use `--color-interactive`. Neither of these share a hue with any identity colour.

---

## Map Layer Colours — Two Access Mechanisms

Map colours (`--color-map-*`) exist in the CSS token system but are consumed differently depending on how the layer was added:

**Base style JSON** (the MapLibre style loaded at initialisation — CARTO, OpenFreeMap, or Martin):
- CSS variables do **not** work here — the style JSON is a static document
- These colours are injected at Vite build time by the style generation plugin (planned Phase 1.5)
- Until the plugin exists, these layers use hardcoded values from the style JSON

**Dynamically-added layers** (`map.addLayer(...)` called from `map.js`):
- CSS variables **do** work — read them at runtime before adding the layer
- Pattern:
```javascript
const root = document.documentElement
const colour = getComputedStyle(root)
  .getPropertyValue('--color-map-boundary').trim()
map.addLayer({ ..., paint: { 'line-color': colour } })
```

All GADM boundary layers, geofences, threat zones, and asset markers use the runtime pattern.

---

## `data-theme` — Who Sets It and When

| Trigger | Mechanism | Value |
|---|---|---|
| Initial page load | `index.html` — hardcoded default | `sentinel-dark` |
| User login | JWT claim `display_mode` → applied by `auth.js` | `sentinel-dark` or `sentinel-night` |
| Commander mid-session | WebSocket `system_config` event → `ws.js` handler | any valid theme |

The WebSocket handler pattern (Phase 2):
```javascript
// ws.js — inside _dispatch()
case 'system_config':
  if (payload.display_mode) {
    document.documentElement.setAttribute('data-theme', payload.display_mode)
  }
  break
```

---

## Adding a New Theme

1. Create `themes/sentinel-night.css`
2. Copy the structure from `semantic.css`
3. Change `:root[data-theme="sentinel-dark"]` to `:root[data-theme="sentinel-night"]`
4. Override only the tokens that differ — unoverridden tokens fall through to `sentinel-dark`
5. Import `themes/sentinel-night.css` in `styles/index.css`

No component changes required.
