#!/bin/bash
# Stops the server, deletes the database (and held recordings), and starts it again
# with only the seed data. Pass --empty to leave the database with only the schema
# and the Dev Mac account/token (no spaces, folders, teammates or notes).
set -euo pipefail
source "$(dirname "$0")/env.sh"
"$SCRIPTS_DIR/stop.sh" || true
rm -rf "$DATA_DIR"
if [ "${1:-}" = "--empty" ]; then export LOCAL_SEED_MINIMAL=1; fi
"$SCRIPTS_DIR/start.sh"
