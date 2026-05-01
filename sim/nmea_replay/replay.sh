#!/usr/bin/env bash
#
# SENTINEL — Breach Scenario Demo Replay
#
# Replays NMEA tracks through gpsd against the running local stack.
# Demonstrates the full breach detection pipeline:
#   NMEA → C parser → PostGIS → NOTIFY → Python → WebSocket → map alert
#
# Prerequisites:
#   - SENTINEL local stack running (make dev)
#   - gpsd installed (sudo apt install gpsd)
#   - gpsfake available (part of gpsd-clients package)
#
# Usage:
#   make dev-sim
#   bash sim/nmea_replay/replay.sh [track_file]
#
# Default track: breach_scenario.nmea
# A vehicle from Tenant BRAVO moves toward and crosses Tenant ALPHA's
# exclusion zone. The breach alert fires in ~30 seconds.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TRACK_FILE="${1:-${SCRIPT_DIR}/tracks/breach_scenario.nmea}"
GPS_DAEMON_SOCKET="${SENTINEL_GPS_SOCKET:-localhost:2947}"

if [[ ! -f "$TRACK_FILE" ]]; then
    echo "ERROR: Track file not found: $TRACK_FILE"
    echo "Available tracks:"
    ls "${SCRIPT_DIR}/tracks/"
    exit 1
fi

echo "================================================================"
echo "SENTINEL Breach Scenario Demo"
echo "Track: $(basename "$TRACK_FILE")"
echo "GPS socket: $GPS_DAEMON_SOCKET"
echo ""
echo "Watch the SENTINEL map for a breach alert in ~30 seconds."
echo "The breach occurs when BRAVO vehicle crosses the ALPHA exclusion zone."
echo "================================================================"
echo ""

# Check gpsfake is available
if ! command -v gpsfake &>/dev/null; then
    echo "ERROR: gpsfake not found. Install: sudo apt install gpsd-clients"
    exit 1
fi

echo "Starting gpsfake replay at 1x speed..."
echo "Press Ctrl+C to stop."
echo ""

# Replay the NMEA file at 1x speed.
# -P: port for gpsd
# -n: don't wait for client to connect
# -c: cycle time between sentences (seconds)
gpsfake -P 2947 -n -c 1 "$TRACK_FILE"
