#!/bin/bash
# Migrates and seeds the local database, builds once, and starts the server in the background.
set -euo pipefail
source "$(dirname "$0")/env.sh"
if [ -f "$SERVER_DIR/server.pid" ] && kill -0 "$(cat "$SERVER_DIR/server.pid")" 2>/dev/null; then
  echo "Already running (pid $(cat "$SERVER_DIR/server.pid")) at $AUTH_URL"; exit 0
fi
fresh=0; [ -f "$DATA_DIR/hobola.db" ] || fresh=1
mkdir -p "$DATA_DIR" "$HOLDING_DIR" "$RELEASES_DIR"
cd "$WEB_DIR"
NODE_ENV=production bun scripts/migrate.ts
# Only a new database is seeded, so a restart keeps whatever the app did to it.
[ "$fresh" = 1 ] && bun scripts/local-seed.ts
if [ ! -f .next/BUILD_ID ] || [ "${REBUILD:-0}" = 1 ]; then
  NODE_ENV=production bun run build
fi
NODE_ENV=production nohup ./node_modules/.bin/next start -p "$PORT" -H "$HOST" >>"$SERVER_DIR/server.log" 2>&1 &
echo $! >"$SERVER_DIR/server.pid"
for _ in $(seq 1 60); do
  if curl -fsS "$AUTH_URL/api/health" >/dev/null 2>&1; then
    echo "Running at $AUTH_URL (pid $(cat "$SERVER_DIR/server.pid")), log: $SERVER_DIR/server.log"; exit 0
  fi
  sleep 0.5
done
echo "Server didn't answer /api/health; see $SERVER_DIR/server.log" >&2; exit 1
