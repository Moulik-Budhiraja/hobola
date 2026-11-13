# Notes for agents

## Never trigger keychain prompts

No build you launch may show a "wants to use your confidential information stored in dev.moulik.hobola.… in your keychain" password prompt. Never ask the user to approve one. If one appears, stop the build that caused it and fix the cause first.

The keychain items (`dev.moulik.hobola.beacon`, `dev.moulik.hobola.notes-server` and any others) only trust the installed app's designated requirement: identifier `dev.moulik.hobola`, signed by `Developer ID Application: Moulik Budhiraja (242F463YCQ)`. These builds all prompt when they touch those items:

- Debug builds (ad-hoc signed as `dev.moulik.hobola.dev`, so the requirement is a cdhash that changes on every rebuild)
- Anything signed with `Apple Development`
- Test variants with another bundle ID (for example `dev.moulik.hobola.updatetest`)
- A Developer ID build changed after signing (plist, `LSEnvironment`) without being re-signed

Rules:

1. Debug builds on the Mac never read or write the real keychain items. Every `SecItem*` call sits behind `#if DEBUG && os(macOS)` and returns nil or an in-memory value there. Pointing `HOBOLA_SERVER` at a dummy server is not enough: `HOBOLA_SERVER_TOKEN` makes `Sharing` treat the app as signed in, and `Sharing.init()` then calls `BeaconKey.load()` in `Shared/Beacon.swift`.
2. A build that must use the real keychain keeps bundle ID `dev.moulik.hobola` and is signed with the Developer ID identity and the release entitlements, the way `scripts/releases/build-app.sh` does. Re-sign it after any change to the bundle.
3. Before launching any build, run `codesign -dr - <app>` and confirm it fits rule 1 or rule 2.
4. Tell any thread or subagent you start that builds or runs the app about these rules.
