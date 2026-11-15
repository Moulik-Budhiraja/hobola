#!/bin/zsh
# Serves web/ on 127.0.0.1 only. Usage: ./serve.sh [port]   (default 3918)
set -euo pipefail
cd "${0:A:h}"
port="${1:-3918}"
if lsof -nP -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1; then
  echo "port $port is taken; pass another one" >&2
  exit 1
fi
echo "meeting page: http://127.0.0.1:$port/meet.html"
echo "control page: http://127.0.0.1:$port/meet.html?control"
echo "fillers:      http://127.0.0.1:$port/filler-01.html ... filler-18.html"
exec python3 -I -m http.server "$port" --bind 127.0.0.1 --directory web
