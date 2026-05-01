#!/usr/bin/env bash
#
# SENTINEL — Migration Runner
# Applies schema/migrations/*.up.sql in numeric order.
# Tracks applied migrations in a schema_migrations table — same concept
# as golang-migrate, implemented in bash + psql.
#
# Usage:
#   bash schema/scripts/run_migrations.sh [up|down] [steps]
#
# Examples:
#   bash schema/scripts/run_migrations.sh up        # apply all pending
#   bash schema/scripts/run_migrations.sh down 1    # roll back 1 step

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
MIGRATIONS_DIR="$REPO_ROOT/schema/migrations"

# Load .env
if [[ -f "$REPO_ROOT/.env" ]]; then
    set -a; source "$REPO_ROOT/.env"; set +a
else
    echo "ERROR: .env not found. Run bootstrap first." && exit 1
fi

DIRECTION="${1:-up}"
STEPS="${2:-}"  # empty = all

DB_URL="postgres://sentinel_migration:${SENTINEL_MIGRATION_PASSWORD}@${SENTINEL_DB_HOST}:${SENTINEL_DB_PORT}/${SENTINEL_DB_NAME}"

psql_run() {
    psql "${DB_URL}?sslmode=disable" "$@"
}

# Ensure tracking table exists
psql_run -c "
CREATE TABLE IF NOT EXISTS schema_migrations (
    version     text        PRIMARY KEY,
    applied_at  timestamptz NOT NULL DEFAULT now()
);" -q

if [[ "$DIRECTION" == "up" ]]; then
    # Collect all .up.sql files sorted numerically
    mapfile -t ALL_UP < <(ls "$MIGRATIONS_DIR"/*.up.sql 2>/dev/null | sort)

    applied=0
    for filepath in "${ALL_UP[@]}"; do
        filename="$(basename "$filepath")"
        version="${filename%.up.sql}"

        # Check if already applied
        count=$(psql_run -t -c "SELECT COUNT(*) FROM schema_migrations WHERE version = '$version';" | tr -d ' \n\r')
        if [[ "$count" -gt 0 ]]; then
            echo "  SKIP  $version (already applied)"
            continue
        fi

        echo "  UP    $version"
        psql_run -f "$filepath" -q

        psql_run -c "INSERT INTO schema_migrations (version) VALUES ('$version');" -q

        applied=$((applied + 1))
        [[ -n "$STEPS" && "$applied" -ge "$STEPS" ]] && break
    done

    echo ""
    echo "Applied $applied migration(s)."

elif [[ "$DIRECTION" == "down" ]]; then
    steps_to_run="${STEPS:-1}"

    # Get the last N applied versions in reverse order
    mapfile -t TO_ROLLBACK < <(psql_run -t -c \
        "SELECT version FROM schema_migrations ORDER BY applied_at DESC, version DESC LIMIT $steps_to_run;" \
        | tr -d ' ' | grep -v '^$')

    if [[ ${#TO_ROLLBACK[@]} -eq 0 ]]; then
        echo "No migrations to roll back."
        exit 0
    fi

    for version in "${TO_ROLLBACK[@]}"; do
        down_file="$MIGRATIONS_DIR/${version}.down.sql"
        if [[ ! -f "$down_file" ]]; then
            echo "ERROR: Down migration not found: $down_file" && exit 1
        fi
        echo "  DOWN  $version"
        psql_run -f "$down_file" -q
        psql_run -c "DELETE FROM schema_migrations WHERE version = '$version';" -q
    done

    echo ""
    echo "Rolled back ${#TO_ROLLBACK[@]} migration(s)."

else
    echo "Usage: $0 [up|down] [steps]"
    exit 1
fi
