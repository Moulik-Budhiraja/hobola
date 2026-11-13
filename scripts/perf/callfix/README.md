# Call fixtures for Hobola's call detector

Real Core Audio processes and a real browser tab for timing `Hobola/Calls`,
instead of a pretend event.

| Path | What |
|---|---|
| `Hobola Fake Call.app` | fakecall, bundle ID `dev.moulik.hobola.fakecall` |
| `$PERF_DIR/callfix/bin/halcheck` | lists Core Audio process objects and their input/output flags |
| `$PERF_DIR/callfix/bin/audiolog.dylib` | with `DYLD_INSERT_LIBRARIES`, logs each process tap and aggregate device Hobola makes or destroys, its time and thread, to `$HOBOLA_AUDIOLOG` |
| `bin/titlecheck` | Hobola's own `MeetingPages.swift` compiled against page titles |
| `web/`, `serve.sh` | meeting page, control page, 18 filler pages, 127.0.0.1 server |
| `HELIUM-RUNBOOK.md` | opening the pages in Helium on the BCU display |
| `src/`, `build.sh` | sources and build script |

## Build

```sh
$CF/build.sh     # swiftc under taskpolicy -b, ad-hoc signed
```

`$CF` below is this folder (scripts/perf/callfix). The built app and
binaries go to `$PERF_DIR/callfix`.

The app's Info.plist is in the bundle and also linked into the executable
(`__TEXT,__info_plist`), and the signature's identifier is the bundle ID.
`titlecheck` is built separately:

```sh
taskpolicy -b swiftc -swift-version 5 <repo>/Hobola/Calls/MeetingPages.swift src/titlecheck/main.swift -o bin/titlecheck
```

## fakecall

Behaves like a call app as Core Audio sees it:

- Two AUHAL (`kAudioUnitSubType_HALOutput`) units. Each gets its device set by
  UID through `kAudioOutputUnitProperty_CurrentDevice`, never the default.
  - Input: `BuiltInMicrophoneDevice` (MacBook Pro Microphone). The samples are
    rendered and dropped.
  - Output: `BuiltInSpeakerDevice` (MacBook Pro Speakers). It plays uniform
    noise of ±2e-4 (about -74 dBFS peak), the same on both channels, so a
    mono mixdown tap still sees samples above 1e-4.
- Checks `AVCaptureDevice.authorizationStatus(for: .audio)` and exits with
  code 3 unless the status is `.authorized`. It never requests access.
- Runs until `--seconds` pass (0 = forever), or until SIGTERM/SIGINT, which
  stop the units cleanly. SIGKILL is safe too: coreaudiod drops the process
  object and stops the device (verified below).
- Logs timestamped lines: `started`, `audio flowing` once both callbacks have
  run, a status line every 10 s, and `stopped (...)`.

Start the executable directly, never with `open`. That way the shell's app
stays the responsible process and keeps its microphone access:

```sh
"$PERF_DIR/callfix/Hobola Fake Call.app/Contents/MacOS/fakecall" --seconds 60
"$PERF_DIR/callfix/Hobola Fake Call.app/Contents/MacOS/fakecall" --seconds 0 &   # until killed
kill -TERM <pid>      # clean hang-up
kill -KILL <pid>      # call app crashing mid-call
```

Options: `--mic-uid UID`, `--speaker-uid UID`, `--no-output` (mic only),
`--amplitude A` (max 0.001). Exit codes: 0 done, 2 usage, 3 no microphone
access, 4 device missing, 5 Core Audio error.

For Hobola to treat it as a call app, add it to the defaults domain of the
build you're timing (not done here):

```sh
defaults write <hobola domain> extraCallAppBundleIDs -array dev.moulik.hobola.fakecall
```

Notes for the detector:

- `CallApp.matching` checks the responsible app's bundle ID before the
  process's own. Started from T3 Code, fakecall's responsible pid is T3 Code
  (Beta), which isn't a call app, so it falls through to
  `dev.moulik.hobola.fakecall`. Started from a terminal belonging to an app
  in the catalog, it would be attributed to that app instead.
- A custom app has the `.micAlone` check, so the mic alone confirms it. The
  output is there for the process tap and the `.twoWayAudio` path.
- While it runs, macOS shows the microphone indicator for the shell's app.

## halcheck

```sh
bin/halcheck                              # every process object
bin/halcheck --pid 123 --pid 456          # these pids
bin/halcheck --bundle net.imput.helium    # exact, or prefix plus "." (helpers too), like CallApp.matches
bin/halcheck --active                     # only processes running input or output
bin/halcheck --devices                    # devices, channel counts, defaults, UIDs
bin/halcheck --tap <pid> [--tap-seconds 2]
```

Columns: Core Audio object ID, pid, responsible pid (the same private call
Hobola uses), `kAudioProcessPropertyIsRunningInput`,
`kAudioProcessPropertyIsRunningOutput`, `kAudioProcessPropertyBundleID`, and
process name. It exits 0 if anything matched and 1 if nothing did, so
`while bin/halcheck --pid $P >/dev/null; do :; done` waits for a process to
go away.

`--tap` taps a pid the way `ProcessTapCapture` does (mono mixdown, private,
unmuted, aggregate device with auto-start) and counts samples above 1e-4. It
checks System Audio Recording with TCC's preflight first and refuses
(exit 3) rather than prompting.

## Meeting page

```sh
$CF/serve.sh [port]     # default 3918; python3 -I -m http.server bound to 127.0.0.1
```

- `meet.html`: title `Meet - hob-fakecall-test`, a big Join button that
  calls `getUserMedia({audio: true})` on click, and a Leave button that
  stops the tracks. It never plays audio.
- `meet.html?control`: same page titled `Mic check control page`, which no
  meeting rule matches. Use it to exercise the browser side without a
  detector counting a call.
- `filler-01.html` … `filler-18.html`: plain pages with distinct titles.
- `index.html`: links to all of them.

See `HELIUM-RUNBOOK.md` for Helium on the BCU display.

## What was checked

On the machine they were written on (macOS 27.2, Swift 6.4): fakecall shows
up as one Core Audio process object with input and output running; SIGTERM
stops it cleanly; after SIGKILL the process object is gone on the first poll
(under 200 ms) and the devices it opened stop running; `--seconds 3` exits 0;
and the meeting page's title gives "Google Meet" through Hobola's own
`MeetingPages.swift`, while the control page's title matches nothing.
