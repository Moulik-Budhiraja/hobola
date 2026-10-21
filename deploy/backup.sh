#!/usr/bin/env bash
# Daily copy of the database, keeping 30 days. rs has no sqlite3, so the
# live container makes the copy.
set -euo pipefail
cd /root/hosting/production/hobola
[[ -f data/hobola.db && -f current.container ]] || exit 0
mkdir -p data/backups
container=$(cat current.container)
runtime=bun
if docker exec "$container" node --version >/dev/null 2>&1; then runtime=node; fi
docker exec "$container" "$runtime" scripts/backup.ts "/data/backups/daily-$(date -u +%Y%m%d).db"
find data/backups -name 'daily-*.db' -mtime +30 -delete
find data/backups -name 'before-*.db' -mtime +90 -delete
