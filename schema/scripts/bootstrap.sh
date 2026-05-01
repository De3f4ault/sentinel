#!/usr/bin/env bash
#
# SENTINEL — Database Bootstrap
# Creates the sentinel database and sets up the migration superuser.
# Run ONCE on a fresh PostgreSQL instance before make migrate-up.
#
# Usage:
#   bash schema/scripts/bootstrap.sh
#
# Prerequisites:
#   - PostgreSQL running locally
#   - Access to the postgres superuser (or equivalent)
#   - .env file at repo root (see .env.example)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

# Load environment
if [[ -f "$REPO_ROOT/.env" ]]; then
    set -a
    source "$REPO_ROOT/.env"
    set +a
else
    echo "ERROR: .env file not found at $REPO_ROOT/.env"
    echo "Copy .env.example to .env and set your passwords first."
    exit 1
fi

DB_NAME="${SENTINEL_DB_NAME:-sentinel}"
DB_HOST="${SENTINEL_DB_HOST:-localhost}"
DB_PORT="${SENTINEL_DB_PORT:-5432}"
PG_SUPERUSER="${PG_SUPERUSER:-postgres}"

echo "================================================================"
echo "SENTINEL Database Bootstrap"
echo "Host: $DB_HOST:$DB_PORT"
echo "Database: $DB_NAME"
echo "================================================================"
echo ""

# 1. Create database (if it doesn't exist)
echo "Creating database '$DB_NAME'..."
psql -U "$PG_SUPERUSER" -h "$DB_HOST" -p "$DB_PORT" -tc \
    "SELECT 1 FROM pg_database WHERE datname = '$DB_NAME'" | grep -q 1 || \
    psql -U "$PG_SUPERUSER" -h "$DB_HOST" -p "$DB_PORT" -c "CREATE DATABASE $DB_NAME;"
echo "  Done."

# 2. Set database-level defaults for RLS session variables
# Prevents current_setting() from throwing when variables are unset
echo "Setting database defaults for RLS session variables..."
psql -U "$PG_SUPERUSER" -h "$DB_HOST" -p "$DB_PORT" -d "$DB_NAME" -c "
    ALTER DATABASE $DB_NAME SET app.current_tenant = '';
    ALTER DATABASE $DB_NAME SET app.current_user_id = '';
"
echo "  Done."

# 3. Set role passwords from .env
echo "Setting role passwords..."
psql -U "$PG_SUPERUSER" -h "$DB_HOST" -p "$DB_PORT" -d "$DB_NAME" <<SQL
    -- Migration role password (used by golang-migrate)
    DO \$\$
    BEGIN
        IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'sentinel_migration') THEN
            CREATE ROLE sentinel_migration LOGIN SUPERUSER PASSWORD '${SENTINEL_MIGRATION_PASSWORD}';
        ELSE
            ALTER ROLE sentinel_migration WITH PASSWORD '${SENTINEL_MIGRATION_PASSWORD}';
        END IF;
    END;
    \$\$;
SQL
echo "  Done."

echo ""
echo "Bootstrap complete. Next steps:"
echo "  1. make migrate-up"
echo "  2. make seed"
echo ""
echo "After migrations, set remaining role passwords:"
echo "  psql -U $PG_SUPERUSER -d $DB_NAME -c \"ALTER ROLE sentinel_api WITH PASSWORD '\$SENTINEL_API_PASSWORD';\""
echo "  psql -U $PG_SUPERUSER -d $DB_NAME -c \"ALTER ROLE sentinel_daemon WITH PASSWORD '\$SENTINEL_DAEMON_PASSWORD';\""
echo "  psql -U $PG_SUPERUSER -d $DB_NAME -c \"ALTER ROLE sentinel_worker WITH PASSWORD '\$SENTINEL_WORKER_PASSWORD';\""
echo "  psql -U $PG_SUPERUSER -d $DB_NAME -c \"ALTER ROLE sentinel_joc WITH PASSWORD '\$SENTINEL_JOC_PASSWORD';\""
