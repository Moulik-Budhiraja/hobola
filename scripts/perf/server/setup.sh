#!/bin/bash
# Copies the repo's web/ into $PERF_DIR/server/web with the local seed script,
# installs its packages and builds it. Run again after web/ changes.
set -euo pipefail
source "$(dirname "$0")/env.sh"
"$SCRIPTS_DIR/stop.sh" >/dev/null 2>&1 || true
mkdir -p "$WEB_DIR"
rsync -a --delete --exclude node_modules --exclude .next "$PERF_REPO/web/" "$WEB_DIR/"
cp "$SCRIPTS_DIR/local-seed.ts" "$WEB_DIR/scripts/local-seed.ts"
(cd "$WEB_DIR" && bun install >/dev/null)
REBUILD=1 "$SCRIPTS_DIR/start.sh"
