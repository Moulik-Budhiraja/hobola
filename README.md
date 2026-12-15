# Hobola

Hobola records and transcribes conversations on a Mac. It uses the Codex CLI to group conversations and write notes. You can use the Mac app on its own. Run a notes server to share notes, connect an iPhone or Apple Watch, or give an AI app access over MCP.

## Run the Mac app

Use an Apple silicon Mac with Xcode, XcodeGen and Rust with Cargo. Install the Codex CLI and sign in with your own account for automatic notes. Run these commands from the repository root.

```sh
xcodegen generate
xcodebuild build -project Hobola.xcodeproj -scheme Hobola -configuration Debug \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/local
scripts/check-launch.sh .build/local/Build/Products/Debug/Hobola.app
```

After the check passes, open `.build/local/Build/Products/Debug/Hobola.app`. The menu bar app asks for microphone access and downloads speech models on first use. The Debug build needs no Apple signing team. It keeps your server sign-in in memory until you quit. The bundled `hobola` command uses the same server and library as the app.

If your Codex account uses different models, set `codexModel` and `lineReviewModel` with `defaults write local.hobola <key> -string <model>`. Substitute your bundle ID if you changed it.

## Run your own notes server

Use Node.js 24 or later and Bun. Each server has its own database and sign-in settings.

```sh
cd web
bun install --frozen-lockfile
cp .env.example .env
openssl rand -hex 32
```

Paste the generated value into `AUTH_SECRET` in `.env`. Create a Google OAuth client of type Web application. Set its authorized redirect URI to `http://localhost:3000/api/auth/callback/google` and fill in `AUTH_GOOGLE_ID` and `AUTH_GOOGLE_SECRET`.

Choose one sign-in rule and leave the other setting empty.

* Set `ALLOWED_EMAIL_DOMAIN=example.org` to admit verified Google Workspace members of that domain. Replace `example.org` with your primary domain.
* Set `ALLOWED_EMAILS=ana@example.org,ben@gmail.com` to admit specific Google accounts, including personal accounts. Replace the examples with the primary addresses you want to use.

Run the migration and start the site from `web/`.

```sh
bun run db:migrate
bun run dev
```

Open [the site](http://localhost:3000) and sign in. Create a space and invite a teammate by email. The same rule applies to invitations and sign-in. An invitation adds the person when they first sign in. Anyone signed in here can open a signed-in link. Public links work without an account.

For a shared deployment, set `AUTH_URL` to the public HTTPS origin, for example `https://notes.example.org`. Register the matching `/api/auth/callback/google` URI with Google. Set `DATABASE_URL` to a persistent SQLite path such as `file:/data/hobola.db`. Run `bun run build`, `bun run db:migrate` and `bun run start` behind your HTTPS proxy. Check `/api/health`. The MCP endpoint is `/mcp`.

## Connect the apps

The Mac defaults to `http://localhost:3000`. For a hosted server, create `Hobola.local.xcconfig` beside `project.yml` and rebuild. Xcode treats a double slash as a comment, so keep the empty `$()` in the URL. Use an origin without a path or trailing slash.

```xcconfig
HOBOLA_SERVER_URL = https:/$()/notes.example.org
HOBOLA_BUNDLE_ID = org.example.hobola
DEVELOPMENT_TEAM = YOURTEAMID
```

Pick a unique bundle ID for your installation and keep it across updates. It determines which local library the Mac opens. Omit the team for a Debug Mac build. Sign in from the Mac app's settings to sync your notes and transcripts.

For iPhone, use an HTTPS server the phone can reach. Enter your own Apple team and bundle ID above, run `xcodegen generate`, open `Hobola.xcodeproj`, and run the `HobolaPhone` scheme on your device. The Watch app, complication and Live Activity inherit the same team and bundle prefix. Sign in with the same account on the Mac and iPhone.

## Checks and releases

From `web/`, run `bun scripts/test-access.ts` to test sign-in rules, devices and invitations with a temporary database. It needs no Google credentials. Run `bun scripts/test-mcp.ts` to test the connector.

Local builds skip automatic updates. See [deployment and signed releases](deploy/README.md) to publish updates from your own server.
