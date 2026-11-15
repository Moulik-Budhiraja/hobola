#!/bin/bash
# prep.sh <build> <data> <run> <scenarios> [VAR=value ...]: gets a timing run
# ready. Takes a fresh clone of $PERF_DIR/data/<data>, resets the test
# server and the debug defaults, and installs $PERF_DIR/builds/<build>.app as
# ~/Applications/Hobola Perf.app with the run's settings in LSEnvironment.
# Then launch "Hobola Perf" (on an agent's own display; never on someone's
# working Mac) and write "go" to $PERF_DIR/runs/<run>/label once its window
# is there. VAR=value pairs add or override settings.
#
# It deletes the dev.moulik.hobola.dev defaults domain, which every debug
# build on the Mac shares, so don't run it beside other debug work.
set -euo pipefail
source "$(dirname "$0")/env.sh"
BUILD=$1; DATA=$2; NAME=$3; SCEN=$4; shift 4
RUN=$PERF_DIR/runs/$NAME
pkill -f 'Hobola Perf.app/Contents/MacOS/Hobola' 2>/dev/null || true
rm -rf "$RUN"; mkdir -p "$RUN"
cp -cR "$PERF_DIR/data/$DATA" "$RUN/data" 2>/dev/null || cp -R "$PERF_DIR/data/$DATA" "$RUN/data"
D=dev.moulik.hobola.dev
defaults delete $D >/dev/null 2>&1 || true
defaults write $D inputDeviceUID "$PERF_MIC_UID"
defaults write $D speakerPassFinishedThrough -date "${PERF_SPEAKER_PASS_THROUGH:-2026-11-13 03:55:55 +0000}"
defaults write $D recordCalls -bool true
defaults write $D showsTranscript -bool true
"$(dirname "$0")/server/reset.sh" >"$RUN/server-reset.log" 2>&1
source "$(dirname "$0")/server/env.sh"
: > "$RUN/label"
mkdir -p "$HOME/Applications"; rm -rf "$PERF_APP"; cp -R "$PERF_DIR/builds/$BUILD.app" "$PERF_APP"
PL="$PERF_APP/Contents/Info.plist"
plutil -replace LSEnvironment -json '{}' "$PL"
setenv() { plutil -replace "LSEnvironment.$1" -string "$2" "$PL"; }
setenv HOBOLA_QUIET 1
setenv HOBOLA_DATA_DIR "$RUN/data"
setenv HOBOLA_HANGS 1
setenv HOBOLA_HANG_LOG "$RUN/hangs.log"
setenv HOBOLA_LABEL_FILE "$RUN/label"
setenv HOBOLA_STDIO_LOG "$RUN/stdout.log"
setenv HOBOLA_AUDIO_FILE "$PERF_DIR/audio/feed.wav"
setenv HOBOLA_SCENARIOS "$SCEN"
setenv HOBOLA_SERVER "http://127.0.0.1:$PORT"
setenv HOBOLA_SERVER_TOKEN "$LOCAL_MAC_TOKEN"
setenv HOBOLA_CODEX "$(cd "$(dirname "$0")" && pwd)/codex-stub"
for pair in "$@"; do setenv "${pair%%=*}" "${pair#*=}"; done
codesign --force --sign "$PERF_SIGN_IDENTITY" --options runtime --entitlements "$PERF_DIR/builds/$BUILD.entitlements" "$PERF_APP" 2>&1 \
  | grep -v 'replacing existing signature' || true
# Never launch a build that could read the real keychain items (AGENTS.md).
if ! "$PERF_REPO/scripts/check-launch.sh" "$PERF_APP"; then rm -rf "$PERF_APP"; echo "not launching $NAME" >&2; exit 1; fi
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$PERF_APP"
echo "run $NAME: build $BUILD, data $DATA, scenarios $SCEN, extra $*, $(date)" > "$RUN/info.txt"
echo "ready: $RUN"
