/**
 * SENTINEL C2 — Tactical Palette (Operations Steel)
 *
 * Responsibilities:
 *   - applyTacticalPalette() — repaints CARTO Dark Matter layers with
 *     hue-shifted, surface-taxonomy-aware colours
 *   - readToken() — CSS custom property reader (private, used by boundaries.js via re-export)
 *
 * Replaces the old brightifyBasemap() which was fragile (only matched simple-hex
 * layers, linear multiplication ≠ perceptual lightness, no surface taxonomy).
 *
 * Strategy: pattern-match CARTO layer IDs → explicit colour per surface type.
 * Colors follow NATO APP-6E dark-mode recommendations.
 *
 * Dependencies:
 *   map/base.js → getMap()
 */

import { getMap } from './base.js'

// ---------------------------------------------------------------------------
// Runtime token reader
// Reads a CSS custom property from html[data-theme] at the moment of call.
// ---------------------------------------------------------------------------
export function readToken(name) {
  return getComputedStyle(document.documentElement)
    .getPropertyValue(name)
    .trim()
}

// ---------------------------------------------------------------------------
// Tactical Palette — Operations Steel
// ---------------------------------------------------------------------------
export function applyTacticalPalette() {
  const map = getMap()

  const P = {
    land:          '#141a26',   // hsl(215,20%,11%) — cool blue-gray base
    ocean:         '#0a1d38',   // hsl(210,60%,13%) — deeper blue, distinct from land
    lake:          '#122840',   // hsl(206,52%,16%) — lakes/rivers, clearly blue
    waterway:      '#0e1e2e',   // hsl(206,50%,12%) — river lines
    urban:         '#232d45',   // hsl(225,20%,21%) — built-up: 10+ L* above land
    forest:        '#111f16',   // hsl(145,25%,9%)  — dark green vegetation
    grass:         '#131d16',   // hsl(140,20%,9%)  — grassland/savanna
    scrub:         '#191d14',   // hsl(80,14%,9%)   — semi-arid scrub
    sand:          '#1d1c14',   // hsl(55,14%,9%)   — desert/sand
    park:          '#111b13',   // hsl(138,24%,9%)  — parks
    rwyHwy:        '#3d5a78',   // hsl(210,35%,36%) — motorway/highway
    rwyPrimary:    '#2d4258',   // hsl(210,30%,26%) — primary roads
    rwySecondary:  '#213040',   // hsl(210,25%,19%) — secondary roads
    rwyLocal:      '#1a2535',   // hsl(210,20%,15%) — local/service roads
    rail:          '#1c2a3a',   // railway lines
    building:      '#1f2940',   // hsl(222,20%,18%) — building footprints
    labelPrimary:  '#b4c2d0',   // hsl(210,18%,76%) — place labels — 6.8:1 WCAG ✓
    labelSecondary:'#8899ae',   // hsl(210,15%,60%) — raised to 3.5:1 WCAG ✓
    halo:          '#0d1420',   // tight text halos to improve legibility
  }

  // Our own layers — never touched here
  const OWN = new Set([
    'sentinel2-sat', 'hillshade',
    'fill-l0', 'fill-l1', 'fill-l2',
    'line-l0', 'line-l1', 'line-l2',
    'geofence-fill', 'geofence-stroke',
    'asset-halo', 'asset-dot', 'asset-label',
  ])

  let n = 0
  const set = (id, prop, val) => {
    try { map.setPaintProperty(id, prop, val); n++ } catch (_) {}
  }

  for (const layer of map.getStyle().layers) {
    const id = layer.id
    if (OWN.has(id)) continue

    switch (layer.type) {
      case 'background':
        set(id, 'background-color', P.land)
        break

      case 'fill': {
        let color = P.land
        if (/water/.test(id))                           color = P.ocean
        else if (/lake|reservoir/.test(id))             color = P.lake
        else if (/wood|forest/.test(id))                color = P.forest
        else if (/grass|meadow|scrub/.test(id))         color = P.grass
        else if (/sand|desert|beach/.test(id))          color = P.sand
        else if (/park|recreation|pitch/.test(id))      color = P.park
        else if (/urban|building|residential|commercial|industrial|civic/.test(id)) color = P.urban
        else if (/landuse|landcover/.test(id))          color = P.land
        set(id, 'fill-color', color)
        break
      }

      case 'line': {
        let color = P.rwyLocal
        if (/water|river|canal/.test(id))               color = P.waterway
        else if (/motorway|highway/.test(id))           color = P.rwyHwy
        else if (/trunk|primary/.test(id))              color = P.rwyPrimary
        else if (/secondary|tertiary/.test(id))         color = P.rwySecondary
        else if (/road|street|link|service|path|track/.test(id)) color = P.rwyLocal
        else if (/rail/.test(id))                       color = P.rail
        else if (/admin|boundary/.test(id))             break  // leave to our layers
        set(id, 'line-color', color)
        break
      }

      case 'symbol':
        set(id, 'text-color',      P.labelPrimary)
        set(id, 'text-halo-color', P.halo)
        break
    }
  }

  console.info(`[SENTINEL] applyTacticalPalette (Operations Steel): ${n} layers painted`)
}
