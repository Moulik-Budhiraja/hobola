#!/bin/zsh
# Builds halcheck, the Core Audio call logger and "Hobola Fake Call.app" into $PERF_DIR/callfix at low priority.
set -euo pipefail
here="${0:A:h}"
source "$here/../env.sh"
out="$PERF_DIR/callfix"
mkdir -p "$out/bin"
taskpolicy -b swiftc -O -swift-version 5 "$here/src/halcheck.swift" -o "$out/bin/halcheck"
# Logs every process tap and aggregate device the app makes or destroys, with
# the thread, to $HOBOLA_AUDIOLOG. Load it with DYLD_INSERT_LIBRARIES.
taskpolicy -b clang -O2 -dynamiclib -framework CoreAudio -framework CoreFoundation \
  "$here/src/audiolog.c" -o "$out/bin/audiolog.dylib"
codesign --force --sign - "$out/bin/audiolog.dylib"

app="$out/Hobola Fake Call.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp "$here/src/Info.plist" "$app/Contents/Info.plist"
# The Info.plist is also linked into the executable, so the bundle ID sticks
# to the binary even when it's started without LaunchServices.
taskpolicy -b swiftc -O -swift-version 5 "$here/src/fakecall.swift" \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$here/src/Info.plist" \
  -o "$app/Contents/MacOS/fakecall"
codesign --force --sign - --identifier dev.moulik.hobola.fakecall "$app"
codesign -dv "$app" 2>&1 | grep -E '^(Identifier|Format|Signature)'
echo "built $out/bin/halcheck, $out/bin/audiolog.dylib and $app"
