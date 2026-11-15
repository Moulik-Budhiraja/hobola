# Notes for agents working on this repo

## Signing and the keychain

The released app's keychain items, dev.moulik.hobola.beacon and dev.moulik.hobola.notes-server, trust only its designated requirement: identifier "dev.moulik.hobola", signed by "Developer ID Application: Moulik Budhiraja (242F463YCQ)". Check it with `codesign -dr - /Applications/Hobola.app`. Any other build that reads those items makes macOS show the owner a password prompt naming the app. Debug builds signed with Apple Development do, ad-hoc builds (whose requirement is a cdhash) do, and so do test variants with another bundle ID. This has happened, repeatedly, from test runs.

Rules for every build you or your subagents launch:

1. A build that may touch the real keychain items keeps bundle ID dev.moulik.hobola and is signed with "Developer ID Application: Moulik Budhiraja (242F463YCQ)" and Hobola/Hobola.entitlements, the way scripts/releases/build-app.sh signs a release. The identity is in the login keychain (`security find-identity -v -p codesigning`). Sign it again after any change to the bundle, such as an Info.plist or LSEnvironment edit, because the edit breaks the signature.
2. Any other build (another bundle ID, ad-hoc, Apple Development, or the Debug configuration) must never call the keychain. Every `SecItem*` call on macOS sits behind `#if DEBUG && os(macOS)` with an in-memory stand-in: see `ServerToken` in Hobola/Sharing/NotesServer.swift and `BeaconKey` in Shared/Beacon.swift. A new keychain item gets the same guard. A debug run takes its values from the environment instead: `HOBOLA_SERVER_TOKEN`, and `HOBOLA_BEACON_KEY` (base64). Point test runs at a test server, or at `HOBOLA_SERVER=http://127.0.0.1:9` when there is none. Test runs with `HOBOLA_DATA_DIR` never ask for Contacts or make a process tap without permission.
3. Before launching anything, run `scripts/check-launch.sh <app>`. It reads `codesign -dr -` and the keychain functions the main executable imports (`nm -u`), and fails unless the build meets rule 1 or rule 2.

Never ask the owner to approve a keychain prompt.

Test runs also never take focus or show windows on the owner's screens. `HOBOLA_QUIET=1` hides the menu bar icon and opens windows off screen for an agent's own display.

## Which Mac runs what

Don't use Background Computer Use (BCU) or open app windows on Moulik's main Mac. Each time BCU opens a window it adds a virtual display and removes it a minute later, and every display change shrinks the windows Moulik is working in. Timing runs that launch Hobola Perf, UI driving and screenshots go to a Mac set aside for agents (Ralph's Mac mini, T3 environment 3c9d43bf-9abc-4d4f-ac6a-bdf19bb8b18d) through delegate_task, with the repo pushed so it can check out the branch. Code reading, builds, tests and headless xctrace runs that open no windows can stay on the main Mac. Pass this rule on to any agent you delegate to. scripts/perf/README.md describes the timing runs.
