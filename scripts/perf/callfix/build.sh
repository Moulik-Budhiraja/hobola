#!/bin/zsh
# Builds halcheck and "Hobola Fake Call.app" into $PERF_DIR/callfix at low priority.
set -euo pipefail
here="${0:A:h}"
source "$here/../env.sh"
out="$PERF_DIR/callfix"
mkdir -p "$out/bin"
taskpolicy -b swiftc -O -swift-version 5 "$here/src/halcheck.swift" -o "$out/bin/halcheck"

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
echo "built $out/bin/halcheck and $app"
