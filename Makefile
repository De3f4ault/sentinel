# SENTINEL — Top-Level Makefile
#
# All commands are documented. Run 'make help' to list them.
# Each target calls into the appropriate subdirectory or script.

.PHONY: help setup
.PHONY: build-c build-api build-frontend build-workers
.PHONY: bootstrap migrate-up migrate-down migrate-status seed load-gadm load-osm load-dem load-satellite load-theatre build-routing verify-routing
.PHONY: api dev dev-full dev-sim logs down
.PHONY: test test-c test-api test-rls test-jwt-forgery
.PHONY: verify-audit verify-tiles
.PHONY: clean

VENV := .venv/bin

# ---------------------------------------------------------------------------
# Configuration — loads from .env (copy .env.example to .env first)
# ---------------------------------------------------------------------------

-include .env
export

COMPOSE_FILE    := docker-compose.yml
MIGRATE_URL     := $(SENTINEL_MIGRATE_URL)
DATABASE_URL    := $(SENTINEL_DATABASE_URL)
MIGRATIONS_DIR  := schema/migrations

# ---------------------------------------------------------------------------
# Help
# ---------------------------------------------------------------------------

help:
	@echo "SENTINEL — Make Targets"
	@echo ""
	@echo "Setup"
	@echo "  make setup            Generate secrets into .env (safe to re-run)"
	@echo "  make dev-full         First-run: setup + start stack + migrate + seed"
	@echo ""
	@echo "Build"
	@echo "  make build-c          Compile GPS daemon and geofence .so"
	@echo "  make build-api        Install Python API dependencies"
	@echo "  make build-workers    Install Python worker dependencies"
	@echo "  make build-frontend   npm install + Vite build"
	@echo ""
	@echo "Database"
	@echo "  make migrate-up       Apply all pending migrations"
	@echo "  make migrate-down     Roll back last migration"
	@echo "  make seed             Load test tenants, assets, geofences"
	@echo "  make load-gadm        Download and ingest GADM admin boundaries"
	@echo "  make load-osm         Download, merge, clip, and ingest OSM roads"
	@echo "  make load-dem         Download Copernicus DEM elevation COG (no aws CLI needed)"
	@echo "  make load-satellite   Download Sentinel-2 TCI COGs for 12 HOA priority areas"
	@echo "  make load-theatre     Run all four loaders (GADM → DEM → OSM → satellite)"
	@echo "  make build-routing    Populate routing_graph from OSM data + build pgr_extractVertices topology"
	@echo "  make verify-routing   Verify routing_graph is populated and A* columns are set"
	@echo ""
	@echo "Development"
	@echo "  make dev              Start full local stack via docker-compose"
	@echo "  make dev-full         First run: setup + start + migrate + seed"
	@echo "  make dev-sim          Start breach_scenario.nmea demo replay"
	@echo "  make logs             Tail all container logs"
	@echo "  make down             Stop and remove all containers"
	@echo ""
	@echo "Testing"
	@echo "  make test             Run all test suites"
	@echo "  make test-c           C: NMEA corpus + geofence bench"
	@echo "  make test-api         Python: full API test suite"
	@echo "  make test-rls         Python: RLS isolation tests ONLY (most critical)"
	@echo ""
	@echo "Security"
	@echo "  make verify-audit     Walk audit_log hash chain, report first break"
	@echo "  make verify-tiles     Verify TiTiler serves satellite + DEM from local storage"
	@echo ""

# ---------------------------------------------------------------------------
# Setup — generate secrets
# ---------------------------------------------------------------------------

setup: ## Generate cryptographically random secrets into .env
	@if [ ! -f .env ]; then cp .env.example .env; echo "Created .env from .env.example"; fi
	@JWT_SECRET=$$(openssl rand -hex 32); \
		sed -i "s|^SENTINEL_JWT_SECRET=.*|SENTINEL_JWT_SECRET=$$JWT_SECRET|" .env; \
		echo "  SENTINEL_JWT_SECRET  → generated (256-bit random)"
	@echo "Setup complete."

# ---------------------------------------------------------------------------
# First-run sequence
# ---------------------------------------------------------------------------

dev-full: setup ## Full first-run: generate secrets, start stack, migrate, seed
	@echo "Starting SENTINEL stack (detached)..."
	docker compose -f $(COMPOSE_FILE) up -d --build
	@echo "Waiting for PostgreSQL (sentinel-postgres)..."
	@timeout 120 bash -c \
		'until docker exec sentinel-postgres \
			pg_isready -U sentinel_migration -d sentinel 2>/dev/null; \
		do sleep 2; done'
	@echo "Running migrations (pass 1 — schema up to 000023)..."
	bash schema/scripts/run_migrations.sh up
	@echo "Installing Procrastinate schema (managed by procrastinate CLI)..."
	docker run --rm \
		--network sentinel_default \
		-e PGHOST=postgres \
		-e PGPORT=5432 \
		-e PGUSER=sentinel_migration \
		-e PGPASSWORD="$$(grep SENTINEL_MIGRATION_PASSWORD .env | cut -d= -f2)" \
		-e PGDATABASE=sentinel \
		sentinel-workers \
		python -m procrastinate --app=sentinel_workers.app.app schema --apply
	@echo "Running migrations (pass 2 — worker grants 000024)..."
	bash schema/scripts/run_migrations.sh up
	@echo "Loading seed data..."
	$(MAKE) seed
	@echo ""
	@echo "================================================================"
	@echo "SENTINEL stack is up."
	@echo "  API:      http://localhost:8000"
	@echo "  Docs:     http://localhost:8000/docs"
	@echo "  Health:   http://localhost:8000/health"
	@echo "  Frontend: http://localhost:5173"
	@echo ""
	@echo "Test logins:"
	@echo "  alpha@sentinel.local / sentinel_dev"
	@echo "  joc@sentinel.local   / sentinel_dev"
	@echo "================================================================"

# ---------------------------------------------------------------------------
# Build
# ---------------------------------------------------------------------------

build-c:
	$(MAKE) -C c/gps_daemon
	$(MAKE) -C c/geofence_engine

build-api:
	$(VENV)/pip install -e "api/.[dev]"

build-workers:
	cd workers && pip install -e ".[dev]"

build-frontend:
	cd frontend && npm install && npm run build

# ---------------------------------------------------------------------------
# Database
# ---------------------------------------------------------------------------

migrate-up:
	bash schema/scripts/run_migrations.sh up

migrate-down:
	bash schema/scripts/run_migrations.sh down 1

migrate-status:
	@psql "$(MIGRATE_URL)?sslmode=disable" -c "SELECT version, applied_at FROM schema_migrations ORDER BY applied_at;" 2>/dev/null || echo "No migrations applied yet."

bootstrap:
	bash schema/scripts/bootstrap.sh

seed:
	psql "$(MIGRATE_URL)" -f schema/seeds/001_test_tenants.sql
	psql "$(MIGRATE_URL)" -f schema/seeds/002_test_users.sql
	psql "$(MIGRATE_URL)" -f schema/seeds/003_test_assets.sql
	psql "$(MIGRATE_URL)" -f schema/seeds/004_test_geofences.sql
	psql "$(MIGRATE_URL)" -f schema/seeds/005_test_operations.sql
	@echo "Seed data loaded. Tenants: ALPHA, BRAVO. JOC: joc@sentinel.local"

load-gadm: ## Download and ingest GADM admin boundaries for theatre countries
	bash infra/scripts/load_gadm.sh

load-osm: ## Download, merge, clip, and ingest OSM road network for theatre
	bash infra/scripts/load_osm.sh

load-dem: ## Download and ingest Copernicus DEM elevation data for theatre
	bash infra/scripts/load_srtm.sh

load-satellite: ## Download Sentinel-2 TCI COGs for 12 HOA priority areas, mosaic to COG
	bash infra/scripts/load_satellite.sh

load-theatre: load-gadm load-dem load-osm load-satellite ## Load all theatre data (GADM → DEM → OSM → satellite)
	@echo ""
	@echo "Theatre data load complete. Air-gap gate: make verify-tiles"

build-routing: ## Populate routing_graph from planet_osm_line OSM data (10-30 min)
	@echo "[build-routing] Step 1/2: Extracting driveable ways from planet_osm_line..."
	@echo "[build-routing] WARNING: 1.28M edges — expect 10-30 minutes total."
	docker exec -i sentinel-postgres psql -U sentinel_migration -d sentinel \
		-f /dev/stdin < infra/scripts/build_routing_graph.sql
	@echo ""
	@echo "[build-routing] Step 2/2: Building topology (pgr_extractVertices + source/target join)..."
	docker exec -i sentinel-postgres psql -U sentinel_migration -d sentinel \
		-f /dev/stdin < infra/scripts/build_routing_topology.sql
	$(MAKE) verify-routing

verify-routing: ## Verify routing_graph is populated and ready for A* queries
	@echo "[verify-routing] Checking routing_graph..."
	@docker exec -i sentinel-postgres psql -U sentinel_migration -d sentinel -c "\
		SELECT \
		  COUNT(*) AS total_edges, \
		  COUNT(*) FILTER (WHERE source IS NOT NULL) AS routable_edges, \
		  COUNT(*) FILTER (WHERE x1 IS NULL) AS missing_heuristic_cols \
		FROM routing_graph;" \
		| grep -E 'total_edges|[0-9]'
	@docker exec -i sentinel-postgres psql -U sentinel_migration -d sentinel -c "\
		SELECT COUNT(*) AS topology_vertices FROM routing_graph_vertices;" 2>/dev/null \
		|| echo "  [WARN] routing_graph_vertices not yet created — run make build-routing"
	@echo "[verify-routing] pgRouting version:"
	@docker exec -i sentinel-postgres psql -U sentinel_migration -d sentinel -tAc "SELECT pgr_version();"

# ---------------------------------------------------------------------------
# Development
# ---------------------------------------------------------------------------

api: ## Start the FastAPI dev server (hot-reload, port 8765)
	@echo "Starting SENTINEL API on http://127.0.0.1:8765"
	cd api && ../$(VENV)/uvicorn sentinel.app:app --host 127.0.0.1 --port 8765 --reload

dev:
	docker compose -f $(COMPOSE_FILE) up

logs: ## Tail logs from all containers
	docker compose -f $(COMPOSE_FILE) logs -f

down: ## Stop and remove all containers (data volume preserved)
	docker compose -f $(COMPOSE_FILE) down

dev-sim: ## Run the breach scenario demo against the running local stack
	@echo "Starting breach scenario replay..."
	@echo "Watch the map for the breach alert in ~30 seconds."
	bash sim/nmea_replay/replay.sh sim/nmea_replay/tracks/breach_scenario.nmea

# ---------------------------------------------------------------------------
# Testing
# ---------------------------------------------------------------------------

test: test-c test-rls test-api

test-c:
	$(MAKE) -C c/gps_daemon test
	$(MAKE) -C c/geofence_engine test

test-api:
	cd api && ../$(VENV)/pytest tests/ -v --tb=short

test-rls:
	@echo "Running RLS isolation tests — these are the most important tests."
	cd api && ../$(VENV)/pytest tests/test_rls.py -v --tb=short
	@echo "RLS tests passed."

# ---------------------------------------------------------------------------
# Security
# ---------------------------------------------------------------------------

verify-audit:
	SENTINEL_DATABASE_URL="$(DATABASE_URL)" python schema/scripts/verify_audit_chain.py

check-dev-jwt: ## Decode VITE_DEV_JWT expiry and warn if within 14 days
	@python3 -c "\
import base64, json, sys, datetime; \
token = None; \
lines = open('frontend/.env.local').read().split('\n') if __import__('os').path.exists('frontend/.env.local') else []; \
token = next((l.split('=',1)[1].strip() for l in lines if l.startswith('VITE_DEV_JWT=')), None); \
sys.exit('ERROR: frontend/.env.local not found or VITE_DEV_JWT missing.\nRun: make dev-jwt-refresh') if not token else None; \
p = token.split('.')[1]; p += '=' * (4-len(p)%4); \
data = json.loads(base64.b64decode(p)); \
exp = datetime.datetime.fromtimestamp(data['exp'], tz=datetime.timezone.utc); \
now = datetime.datetime.now(datetime.timezone.utc); \
days = (exp - now).days; \
print(f'VITE_DEV_JWT expires: {exp.strftime(\"%Y-%m-%d %H:%M UTC\")} ({days} days remaining)'); \
(print('WARNING: Token expires in < 14 days — run: make dev-jwt-refresh') or sys.exit(1)) if days < 14 else print('STATUS: OK'); \
"

verify-tiles: ## Verify TiTiler is serving both satellite and DEM tiles from local storage
	@echo "[verify-tiles] Gate: both satellite AND elevation must be local before external demo."
	@echo ""
	@echo "Checking TiTiler satellite COG..."
	@curl -sf "http://localhost:3001/cog/info?url=file:///sat/hoa-2024.tif" > /dev/null \
		&& echo "  [PASS] Satellite COG accessible via TiTiler" \
		|| (echo "  [FAIL] Satellite COG not accessible — run STAC download and gdal_mosaic" && exit 1)
	@echo "Checking TiTiler elevation COG..."
	@curl -sf "http://localhost:3001/cog/info?url=file:///dem/hoa-dem.tif" > /dev/null \
		&& echo "  [PASS] Elevation COG accessible via TiTiler" \
		|| (echo "  [FAIL] Elevation COG not accessible — run make load-dem and convert to COG" && exit 1)
	@echo "Checking satellite tile render..."
	@curl -sf "http://localhost:3001/cog/tiles/6/40/32.png?url=file:///sat/hoa-2024.tif" > /dev/null \
		&& echo "  [PASS] Satellite tile renders correctly" \
		|| (echo "  [FAIL] Satellite tile render failed" && exit 1)
	@echo ""
	@echo "[verify-tiles] PASS — stack is air-gap ready for external demonstration."

# ---------------------------------------------------------------------------
# Clean
# ---------------------------------------------------------------------------

clean:
	$(MAKE) -C c/gps_daemon clean
	$(MAKE) -C c/geofence_engine clean
	find . -type d -name __pycache__ -exec rm -rf {} + 2>/dev/null || true
	find . -name "*.pyc" -delete 2>/dev/null || true
