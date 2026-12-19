/**
 * SENTINEL C2 — Threat Intelligence Layer (Phase 3)
 *
 * Stub module — import chain established now so main.js boot sequence
 * does not change when Phase 3 implementation begins.
 *
 * Responsibilities (Phase 3):
 *   - initThreatLayer(token) — load ACLED threat events, render heatmap + markers
 *   - handleThreatEvent(msg) — WS threat_event → add marker, update heatmap
 *
 * Dependencies (Phase 3):
 *   map/base.js → getMap()
 *   store.js    → threatStore
 */

import { getMap } from './base.js'        // eslint-disable-line no-unused-vars
import { threatStore } from '../store.js'  // eslint-disable-line no-unused-vars

/** @param {string|null} _token */
export async function initThreatLayer(_token) {
  // Phase 3 implementation
}

/** @param {object} _msg */
export function handleThreatEvent(_msg) {
  // Phase 3 implementation
}
