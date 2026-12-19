# Environment Variable Scoping — SENTINEL C2

## The Problem This Document Exists to Prevent

During Phase 2A implementation, `VITE_DEV_JWT` was added to the root `.env` file and
was invisible to the Vite dev server. The discovery process took a full session loop.
This document prevents that from happening again.

---

## Container → Environment File Mapping

| Container | Reads | Mechanism |
|---|---|---|
| `sentinel-postgres` | `.env` (root) | `env_file: [.env]` in compose |
| `sentinel-api` | `.env` (root) | `env_file: [.env]` in compose |
| `sentinel-pgbouncer` | `.env` (root) | `env_file: [.env]` in compose |
| `sentinel-tiles` | `.env` (root) | `env_file: [.env]` in compose |
| `sentinel-frontend` | **NOT** `.env` (root) | **No `env_file` directive** |
| `sentinel-frontend` | `frontend/.env.local` | Vite reads from its own `root` dir |
| `sentinel-frontend` | `frontend/.env` | Vite reads from its own `root` dir |

### Why the frontend service has no `env_file`

The root `.env` contains backend secrets: `POSTGRES_PASSWORD`, `JWT_SECRET`,
`PGBOUNCER_STATS_USERS`, daemon credentials. Passing these to the frontend container
is a blast radius expansion — if the frontend container is ever compromised, the
attacker should not have the database password.

This is intentional. Frontend and backend environment variables are different concerns.

---

## Frontend Environment Variable Rules

**Rule 1: Only `VITE_*` prefixed vars reach the browser.**

Vite strips all non-`VITE_*` variables from `import.meta.env` at build time.
Even if a secret somehow appeared in the frontend container's environment, it would
not be exposed to browser code unless prefixed with `VITE_`.

**Rule 2: Frontend env files live in `frontend/`.**

The Vite dev server (`working_dir: /app`, mounted from `./frontend`) reads:

```
frontend/.env              # Committed. Theatre-neutral frontend defaults.
frontend/.env.local        # NOT committed. Per-developer overrides and secrets.
frontend/.env.production   # NOT committed. Production values (built image only).
```

**Rule 3: `frontend/.env.local` is gitignored. Do not commit it.**

It contains dev JWTs and other per-developer credentials. The `.gitignore` at both
root and `frontend/` exclude `*.local`.

---

## Current Frontend Environment Variables

| Variable | Source | Purpose |
|---|---|---|
| `VITE_THEATRE_*` | `schema/theatre.env` (via vite.config.js plugin) | Map centre, bbox, zoom |
| `VITE_SAT_TILES_URL` | `frontend/.env` or `frontend/.env.local` | TiTiler satellite endpoint |
| `VITE_DEM_TILES_URL` | `frontend/.env` or `frontend/.env.local` | TiTiler DEM endpoint |
| `VITE_DEV_JWT` | `frontend/.env.local` **only** | 90-day dev Commander JWT |

The `VITE_THEATRE_*` variables are special — they are injected by a vite.config.js
plugin that reads `../schema/theatre.env` (relative to `frontend/`). This file is
committed and is the single source of truth for theatre geography. Changing the
theatre centre or bbox requires only editing `schema/theatre.env` and rebuilding.

---

## Adding a New Frontend Variable — Checklist

1. Decide: is this a **committed default** or a **per-developer secret**?
   - Default → add to `frontend/.env`
   - Secret / per-developer → add to `frontend/.env.local` (document in this file)

2. Prefix it with `VITE_` or Vite will silently drop it.

3. Reference it in code as `import.meta.env.VITE_YOUR_VAR`.

4. If the variable needs to be available to the Vite dev server, restart the
   frontend container after adding it:
   ```bash
   docker compose restart frontend
   ```
   Vite only reads `.env` files on server startup, not on hot reload.

5. Add a row to the table above in this document.

---

## Adding a New Backend Variable — Checklist

1. Add to `.env` (root).
2. The frontend container will NOT see it — this is correct.
3. If a backend variable's value also needs to be a frontend variable, define it
   separately with a `VITE_` prefix in `frontend/.env`.

---

## The `schema/theatre.env` Special Case

`schema/theatre.env` is neither a backend nor a frontend env file. It is a
geography configuration file in INI format. The `vite.config.js` plugin reads it
and injects each key as `import.meta.env.VITE_<KEY>`. This means:

- Changing the map centre → edit `schema/theatre.env` only
- No docker-compose changes needed
- The value is baked into the JS bundle at build time via `define` — not a runtime variable

This pattern keeps theatre geography as a single-source-of-truth configuration file
separate from secrets, which is the correct separation.
