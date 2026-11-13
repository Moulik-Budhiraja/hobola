# Notes for agents working on this repo

## Debug builds never touch the keychain

A Debug build of the Mac app is signed ad hoc, so its identity changes on
every rebuild and the real keychain items don't trust it. Any keychain read
from one makes macOS ask the owner for their login password. This has
happened, repeatedly, from test runs.

- Every `SecItem*` call on macOS sits behind `#if DEBUG && os(macOS)` with an
  in-memory stand-in: see `ServerToken` in `Hobola/Sharing/NotesServer.swift`
  and `BeaconKey` in `Shared/Beacon.swift`. A new keychain item gets the same
  guard.
- A debug run takes its values from the environment instead:
  `HOBOLA_SERVER_TOKEN` and `HOBOLA_BEACON_KEY` (base64).
- A build that really needs the keychain must be signed
  `Developer ID Application: Moulik Budhiraja (242F463YCQ)` with bundle ID
  `dev.moulik.hobola`. Check with `codesign -dr - <app>` before launching
  anything, and never launch an ad-hoc build that links `SecItemCopyMatching`:
  `nm -u <app>/Contents/MacOS/* | grep SecItem` should print nothing.
- Never ask the owner to approve a keychain prompt.
