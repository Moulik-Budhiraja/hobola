# Timing runs

Scripts for measuring main-thread stalls in a test build. A run launches
"Hobola Perf" (a renamed Debug build, bundle ID dev.moulik.hobola.dev) on a
copy of a data folder, with HangWatch logging every main-thread stall over
100 ms with its stack, and PerfRun driving the scenarios named in
HOBOLA_SCENARIOS.

Runs open windows. Only run them on a Mac set aside for agents, never on
someone's working Mac, and follow the keychain rules in AGENTS.md.

## Setup

```sh
source scripts/perf/env.sh          # PERF_DIR (~/hobola-perf), PERF_SIGN_IDENTITY, PERF_MIC_UID
scripts/perf/server/setup.sh        # test notes server on 127.0.0.1:3917 (needs bun)
scripts/perf/callfix/build.sh       # fake call app, for the real-call scenario
python3 -I scripts/perf/make_test_data.py --source <data folder>   # $PERF_DIR/data/real and x4
```

`make_test_data.py` only reads the source. `real` is a clone of it, and `x4`
adds three shifted replicas of every day. For the language pass, copy a data
folder and run `make_language_due.py <copy> <day>...` on it. `make_lines.py`
cuts a speech file (a line every 3-5 s) out of a data folder's recordings,
for HOBOLA_AUDIO_FILE or HOBOLA_IPHONE_CLIP.

## A run

```sh
scripts/perf/build.sh fix                       # this checkout -> $PERF_DIR/builds/fix.app
scripts/perf/build.sh base ../baseline-tree     # another checkout
scripts/perf/prep.sh fix real fix-real "launch,pages,live" HOBOLA_LIVE_MINUTES=5
open -a "$HOME/Applications/Hobola Perf.app"
echo go > "$PERF_DIR/runs/fix-real/label"        # once the window is up
scripts/perf/wait.sh fix-real
python3 scripts/perf/stalls.py "$PERF_DIR/runs/fix-real/hangs.log"
```

`prep.sh` refuses to install a build that `scripts/check-launch.sh` rejects.
It also resets the test server and deletes the dev.moulik.hobola.dev
defaults, which every debug build on the Mac shares.

`stalls.py` lists each stall with the scenario it happened in and the app
functions it spent most samples in. `xthangs.py` labels the hangs from an
Instruments trace (`xctrace record --instrument Hangs`) the same way.

## Scenarios

launch, window-reopen, pages, big-note, scroll-transcript, select-text,
search, menu-panel, live, speakers, segmentation, language-pass, sync,
find-transcript, move-conversation, panel-controls, settings, mic-switch, device-list, sleep-wake, call, iphone-recording,
forget, idle, recheck, memory, real-panel and real-call. Each is a function in
Hobola/PerfRun.swift, which says what it drives.

Some drive the real thing and some stand in for it:

- sleep-wake posts NSWorkspace's sleep and wake notifications. The Mac does
  not sleep.
- mic-switch makes a private aggregate device, switches capture to it and
  destroys it mid-recording, the way an unplugged USB mic disappears. It
  does not cover a Bluetooth route change.
- call uses a stand-in call event. real-call starts the fake call app in
  callfix/ (a real process holding the mic and playing audio) and reads the
  tabs of a running Helium through Accessibility.
- menu-panel opens the stand-in panel. real-panel waits while someone opens
  and closes the real menu bar panel (HOBOLA_MENU_ICON=1 shows the icon in
  a quiet run).

## Idle updates

update-test/README.md runs the idle-install check against a local Sparkle
feed.
