# Hobola on rs

The notes server runs at https://notes.proletic.co. Nginx Proxy Manager forwards
that host to `http://hobola-web:3000` on the `nginx-proxy_default` network, and
whichever container holds the `hobola-web` alias serves it.

```text
/root/hosting/production/hobola/
├── app/                  source of the deployed commit (app.previous/ is the one before)
├── config/app.env        root-only secrets: Google OAuth, AUTH_SECRET, AUTH_URL
├── data/
│   ├── hobola.db         SQLite (WAL)
│   ├── holding/          phone recordings until the home Mac has them, then deleted
│   └── backups/          daily-*.db for 30 days, before-<version>-*.db per deploy
├── deploy/               copies of these files
├── history/              one JSON file per release
├── updates/public/       appcast.xml, ios.json and releases/ (*.dmg, *.ipa), mounted at /releases
├── incoming/             staging for releases in progress
└── current.* previous.*  the live and previous container and version
```

Releases are tagged on main and run by `.github/workflows/`:

- `server/vX.Y.Z` runs `deploy-server.sh`. It builds `hobola-web:X.Y.Z` from the
  tagged source, backs up and migrates the database, starts
  `hobola-web-X-Y-Z` beside the live container, and moves the alias to it once
  `/api/health` answers. The old container is stopped and kept.
- `app/vX.Y.Z` builds, signs and notarizes the Mac app, then `publish-app.py`
  adds the DMG and its appcast item to `updates/public`.

The iPhone app has no tag. `scripts/releases/release-ios-locally.sh X.Y.Z`
builds it on a Mac whose Xcode is signed in to the team, and publishes it to
`updates/public` for https://notes.proletic.co/download/ios. It installs only
on devices registered to the team.

To roll the server back to the previous container (it doesn't undo migrations):

```sh
/root/hosting/production/hobola/deploy/rollback-server.sh
```

Routine checks:

```sh
cd /root/hosting/production/hobola
cat current.version current.container
docker logs --tail 100 "$(cat current.container)"
systemctl list-timers hobola-backup.timer
```
