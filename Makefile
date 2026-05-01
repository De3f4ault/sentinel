# SENTINEL — Top-Level Makefile
#
# All commands are documented. Run 'make help' to list them.
# Each target calls into the appropriate subdirectory or script.

.PHONY: help build-c build-api build-frontend build-workers
.PHONY: bootstrap migrate-up migrate-down migrate-status seed load-theatre
.PHONY: dev dev-sim
.PHONY: test test-c test-api test-rls test-jwt-forgery
.PHONY: verify-audit
.PHONY: clean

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
	@echo "  make load-theatre     Load OSM + SRTM + GADM for configured theatre"
	@echo ""
	@echo "Development"
	@echo "  make dev              Start full local stack via docker-compose"
	@echo "  make dev-sim          Start breach_scenario.nmea demo replay"
	@echo ""
	@echo "Testing"
	@echo "  make test             Run all test suites"
	@echo "  make test-c           C: NMEA corpus + geofence bench"
	@echo "  make test-api         Python: full API test suite"
	@echo "  make test-rls         Python: RLS isolation tests ONLY (most critical)"
	@echo ""
	@echo "Security"
	@echo "  make verify-audit     Walk audit_log hash chain, report first break"
	@echo ""

# ---------------------------------------------------------------------------
# Build
# ---------------------------------------------------------------------------

build-c:
	$(MAKE) -C c/gps_daemon
	$(MAKE) -C c/geofence_engine

build-api:
	cd api && pip install -e ".[dev]"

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

load-theatre: ## Requires THEATRE_REGION env var, e.g. make load-theatre THEATRE_REGION=east-africa
	@test -n "$(THEATRE_REGION)" || (echo "ERROR: THEATRE_REGION not set" && exit 1)
	bash schema/scripts/load_osm.sh $(THEATRE_REGION)
	bash schema/scripts/load_srtm.sh $(THEATRE_REGION)
	bash schema/scripts/load_gadm.sh $(THEATRE_REGION)
	@echo "Theatre $(THEATRE_REGION) loaded."

# ---------------------------------------------------------------------------
# Development
# ---------------------------------------------------------------------------

dev:
	docker compose -f $(COMPOSE_FILE) up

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
	cd api && pytest tests/ -v --tb=short

test-rls:
	@echo "Running RLS isolation tests — these are the most important tests."
	cd api && pytest tests/test_rls.py tests/test_jwt_trust_chain.py -v --tb=short
	@echo "RLS tests passed."

# ---------------------------------------------------------------------------
# Security
# ---------------------------------------------------------------------------

verify-audit:
	SENTINEL_DATABASE_URL="$(DATABASE_URL)" python schema/scripts/verify_audit_chain.py

# ---------------------------------------------------------------------------
# Clean
# ---------------------------------------------------------------------------

clean:
	$(MAKE) -C c/gps_daemon clean
	$(MAKE) -C c/geofence_engine clean
	find . -type d -name __pycache__ -exec rm -rf {} + 2>/dev/null || true
	find . -name "*.pyc" -delete 2>/dev/null || true
