#!/usr/bin/env bash
# Deploys one version of the web app on rs. Run as root on rs:
#
#   deploy-server.sh <version> <source.tar>
#
# <source.tar> is `git archive` of the commit being deployed. The script
# builds an image from it, backs up and migrates the database, starts the new
# container beside the old one, and moves the hobola-web network alias to it
# once it is healthy. The old container is stopped but kept for rollback.
set -euo pipefail

root=/root/hosting/production/hobola
network=nginx-proxy_default
alias=hobola-web
version=${1:?version}
source_tar=${2:?source tarball}

[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Bad version: $version" >&2; exit 1; }
cd "$root"
exec 9>deploy.lock
flock 9

[[ -f config/app.env ]] || { echo "Missing config/app.env" >&2; exit 1; }
mkdir -p data/backups history/server updates/public/releases

if [[ -f current.version && $(cat current.version) == "$version" ]] && docker inspect -f '{{.State.Running}}' "$(cat current.container)" 2>/dev/null | grep -q true; then
  echo "$version is already live"
  exit 0
fi

# Source for this version, kept as app/ like the other services here.
rm -rf app.next
mkdir app.next
tar -xf "$source_tar" -C app.next
rm -rf app.previous
[[ -d app ]] && mv app app.previous
mv app.next app
mkdir -p deploy
cp -r app/deploy/. deploy/

image=hobola-web:$version
docker build -t "$image" -f app/deploy/Dockerfile.web app/web

run_env=(--env-file config/app.env -e DATABASE_URL=file:/data/hobola.db -e RELEASES_DIR=/releases -e APP_VERSION="$version")
mounts=(-v "$root/data:/data" -v "$root/updates/public:/releases:ro")

if [[ -f data/hobola.db ]]; then
  docker run --rm "${run_env[@]}" "${mounts[@]}" "$image" \
    node scripts/backup.ts "/data/backups/before-$version-$(date -u +%Y%m%dT%H%M%SZ).db"
fi
docker run --rm "${run_env[@]}" "${mounts[@]}" "$image" node scripts/migrate.ts

candidate=hobola-web-${version//./-}
docker rm -f "$candidate" >/dev/null 2>&1 || true
docker run -d --name "$candidate" --restart unless-stopped \
  "${run_env[@]}" "${mounts[@]}" --network "$network" "$image" >/dev/null

healthy=false
for _ in $(seq 1 60); do
  if docker exec "$candidate" wget -qO- http://127.0.0.1:3000/api/health >/dev/null 2>&1; then
    healthy=true
    break
  fi
  sleep 1
done
if [[ $healthy != true ]]; then
  echo "New container never became healthy:" >&2
  docker logs --tail 80 "$candidate" >&2 || true
  docker rm -f "$candidate" >/dev/null
  exit 1
fi

# Hand the alias the proxy forwards to over to the new container.
docker network disconnect "$network" "$candidate"
docker network connect --alias "$alias" "$network" "$candidate"
old=""
[[ -f current.container ]] && old=$(cat current.container)
if [[ -n $old && $old != "$candidate" ]]; then
  docker network disconnect "$network" "$old" >/dev/null 2>&1 || true
  docker stop --time 30 "$old" >/dev/null 2>&1 || true
fi

# Keep the previous container for rollback and remove older ones.
if [[ -f previous.container ]]; then
  older=$(cat previous.container)
  if [[ $older != "$candidate" && $older != "$old" ]]; then
    docker rm -f "$older" >/dev/null 2>&1 || true
  fi
fi
if [[ -n $old && $old != "$candidate" ]]; then
  cp current.container previous.container
  cp current.version previous.version
fi
echo "$candidate" > current.container.tmp && mv current.container.tmp current.container
echo "$version" > current.version.tmp && mv current.version.tmp current.version
printf '{"version":"%s","container":"%s","deployedAt":"%s"}\n' "$version" "$candidate" "$(date -u +%FT%TZ)" > "history/server/v$version.json"
docker image prune -f >/dev/null

# The systemd units for backups, updated with each deploy.
install -m 644 deploy/systemd/hobola-backup.service deploy/systemd/hobola-backup.timer /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now hobola-backup.timer >/dev/null

echo "Deployed $version as $candidate"
