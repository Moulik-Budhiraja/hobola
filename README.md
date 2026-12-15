# Hobola

Hobola records and transcribes conversations on a Mac. It uses the Codex CLI to group conversations and write notes. You can use the Mac app on its own. Run a notes server to share notes, connect an iPhone or Apple Watch, or give an AI app access over MCP.

## Pair the Mac app

One signed, notarized copy of Hobola for Mac works with any Hobola server. If you have a build with the Notes server field, you can skip the build steps.

1. Drag Hobola from the disk image into Applications and open it.
2. In **Settings → Account**, enter your server address, such as `https://notes.example.org`. Choose **Switch & Reopen** if the address changed.
3. Choose **Sign in with Google** and use an account your server accepts.

Each server has its own notes, recordings, sign-in and sync history. Switching opens a separate library. Enter a previous address to return to its library, or choose **Use default** to return to the original one. The bundled command follows your selection. Updates still come from the publisher of your copy of Hobola.

For automatic notes, install the Codex CLI and sign in with your own account.

## Build the Mac app from source

Use an Apple silicon Mac with Xcode, XcodeGen and Rust with Cargo. Run these commands from the repository root.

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

Local Mac builds default to `http://localhost:3000`. Use HTTPS for remote servers. To offer the same installer on your server’s Download page, set `MAC_DOWNLOAD_URL` to a signed DMG link or a publisher’s `https://downloads.example.org/releases/latest` URL. A release hosted on your own server takes precedence. You only need the [Mac release tools](deploy/README.md) if you want to publish your own builds.

## Build for iPhone and Apple Watch

To set the phone’s server and signing team, create `Hobola.local.xcconfig` beside `project.yml`. This also sets the default server for Mac builds from this checkout. Xcode treats a double slash as a comment, so keep the empty `$()` in the URL. Use an HTTPS origin without a path or trailing slash.

```xcconfig
HOBOLA_SERVER_URL = https:/$()/notes.example.org
HOBOLA_BUNDLE_ID = org.example.hobola
DEVELOPMENT_TEAM = YOURTEAMID
```

Pick a unique bundle ID and keep it across updates. Enter your Apple team, run `xcodegen generate`, open `Hobola.xcodeproj`, and run the `HobolaPhone` scheme on your device. The Watch app, complication and Live Activity inherit the same team and bundle prefix. Sign in with the same account on the Mac and iPhone.

## Checks and releases

From `web/`, run `bun scripts/test-access.ts` to test sign-in rules, devices and invitations with a temporary database. It needs no Google credentials. Run `bun scripts/test-pairing.ts` to check the Mac installer link and browser sign-in callback. Run `bun scripts/test-mcp.ts` to test the connector.

Local builds skip automatic updates. See [deployment and signed releases](deploy/README.md) to publish updates from your own server.
