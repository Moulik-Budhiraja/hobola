#!/usr/bin/env bash
# Switches back to the previous container. Migrations aren't undone, so only
# roll back across releases that didn't change the database.
set -euo pipefail
root=/root/hosting/production/hobola
network=nginx-proxy_default
cd "$root"
exec 9>deploy.lock
flock 9
current=$(cat current.container)
previous=$(cat previous.container)
docker start "$previous" >/dev/null
for _ in $(seq 1 60); do
  docker exec "$previous" wget -qO- http://127.0.0.1:3000/api/health >/dev/null 2>&1 && break
  sleep 1
done
docker network disconnect "$network" "$previous" >/dev/null 2>&1 || true
docker network connect --alias hobola-web "$network" "$previous"
docker network disconnect "$network" "$current" >/dev/null 2>&1 || true
docker stop --time 30 "$current" >/dev/null
cp current.container rollback.container && cp previous.container current.container && mv rollback.container previous.container
cp current.version rollback.version && cp previous.version current.version && mv rollback.version previous.version
echo "Rolled back to $(cat current.version)"
