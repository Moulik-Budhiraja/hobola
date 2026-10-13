#!/usr/bin/env bash
# Daily copy of the database, keeping 30 days.
set -euo pipefail
cd /root/hosting/production/hobola/data
[[ -f hobola.db ]] || exit 0
mkdir -p backups
sqlite3 hobola.db ".backup backups/daily-$(date -u +%Y%m%d).db"
find backups -name 'daily-*.db' -mtime +30 -delete
find backups -name 'before-*.db' -mtime +90 -delete
