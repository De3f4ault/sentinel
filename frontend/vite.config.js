import { defineConfig } from 'vite'
import { readFileSync }  from 'fs'
import { resolve }       from 'path'

// ---------------------------------------------------------------------------
// Parse theatre.env — single source of truth for all theatre constants.
// Exposed to the application as import.meta.env.VITE_THEATRE_* so nothing
// is hardcoded in the frontend source.
// ---------------------------------------------------------------------------
function loadTheatreEnv() {
  const envPath = resolve(__dirname, '../schema/theatre.env')
  try {
    return readFileSync(envPath, 'utf-8')
      .split('\n')
      .reduce((acc, line) => {
        const trimmed = line.trim()
        if (!trimmed || trimmed.startsWith('#')) return acc
        const eq = trimmed.indexOf('=')
        if (eq < 0) return acc
        const key = trimmed.slice(0, eq).trim()
        const val = trimmed.slice(eq + 1).trim().replace(/^["']|["']$/g, '')
        acc[key] = val
        return acc
      }, {})
  } catch {
    console.warn('[vite] Could not read ../schema/theatre.env — using defaults')
    return {}
  }
}

const theatre = loadTheatreEnv()

// Expose every theatre.env key as VITE_THEATRE_* and VITE_BASEMAP_*
const theatreDefines = Object.fromEntries(
  Object.entries(theatre).map(([k, v]) => [`import.meta.env.VITE_${k}`, JSON.stringify(v)])
)

export default defineConfig({
  define: theatreDefines,

  server: {
    host:  '0.0.0.0',
    port:  5173,
    proxy: {
      // Proxy API calls to FastAPI — no CORS config needed in dev
      '/api': {
        target:      'http://api:8000',
        changeOrigin: true,
        rewrite:     (path) => path.replace(/^\/api/, ''),
      },
      '/ws': {
        target:    'ws://api:8000',
        ws:        true,
        changeOrigin: true,
      },
    },
  },

  build: {
    outDir:    '../infra/static',
    emptyOutDir: true,
  },
})
