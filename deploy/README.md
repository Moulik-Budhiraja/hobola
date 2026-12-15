# Optional release automation

For a standalone server, follow the [setup guide](../README.md). The tag workflows use self-hosted GitHub runners and a Linux host with Docker, systemd, Python 3 and SSH. Create `/root/hosting/production/hobola/config/app.env` on that host with the server settings from [the example](../web/.env.example). Use unquoted values for Docker. Set the sign-in rule explicitly, including when upgrading an older deployment. The deploy script supplies the database and releases paths.

Set the repository variable `HOBOLA_SERVER_URL` to the same HTTPS origin as `AUTH_URL`, without a trailing slash. Mac releases also need `HOBOLA_BUNDLE_ID`, `HOBOLA_TEAM_ID` and `HOBOLA_SPARKLE_KEY` (the public Ed25519 key). Use the same bundle ID and signing keys for subsequent builds.

The workflows read SSH and signing secrets from the GitHub `production` environment. `scripts/releases/setup-github.sh` can populate them from a Mac. Export the repository variables above, `HOBOLA_REPO` (owner/repository), `HOBOLA_DEPLOY_HOST` (SSH host) and `APPLE_ISSUER_ID`. Check the signing files and Sparkle account listed in the script before running it. It replaces the destination secrets.

For local releases export the same build settings and SSH host. `HOBOLA_SIGNING_DIR` overrides the default signing directory, `~/.config/hobola-release`. The iPhone script uses the Apple team signed in to Xcode.

## Server layout

Configure the HTTPS proxy to forward your host to `http://hobola-web:3000` on the Docker network `nginx-proxy_default`. The active container holds the `hobola-web` alias.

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
- `app/vX.Y.Z` builds, signs and notarizes the Mac app, then `release.py publish`
  adds the DMG and its appcast item to `updates/public`.

The iPhone app has no tag. `scripts/releases/release-ios-locally.sh X.Y.Z`
builds it on a Mac whose Xcode is signed in to the team, and publishes it to
`updates/public` for /download/ios. It installs only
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
