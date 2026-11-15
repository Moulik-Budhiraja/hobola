#!/bin/bash
# Stops the background server started by start.sh.
source "$(dirname "$0")/env.sh"
if [ -f "$SERVER_DIR/server.pid" ]; then
  kill "$(cat "$SERVER_DIR/server.pid")" 2>/dev/null && echo "Stopped" || echo "Wasn't running"
  rm -f "$SERVER_DIR/server.pid"
fi
# next start forks a worker; make sure nothing is left on the port.
pids=$(lsof -tiTCP:"$PORT" -sTCP:LISTEN 2>/dev/null || true)
[ -n "$pids" ] && kill $pids 2>/dev/null || true
