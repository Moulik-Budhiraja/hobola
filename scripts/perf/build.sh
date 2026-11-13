#!/bin/bash
# build.sh <name> [source tree]: an optimized Debug build of a checkout (this
# one by default), staged as $PERF_DIR/builds/<name>.app and renamed "Hobola
# Perf" so it can't be mistaken for the installed app. Debug builds never call
# the keychain (see AGENTS.md); the check at the end refuses any that do.
set -euo pipefail
source "$(dirname "$0")/env.sh"
NAME=$1; TREE=${2:-$PERF_REPO}
DD=$PERF_DIR/dd-$NAME; DST=$PERF_DIR/builds/$NAME.app
signing=()
[ "$PERF_SIGN_IDENTITY" = "-" ] && signing=(CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM=)
cd "$TREE"
xcodegen generate >/dev/null
xcodebuild -project Hobola.xcodeproj -scheme Hobola -configuration Debug -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$DD" PRODUCT_BUNDLE_IDENTIFIER=dev.moulik.hobola.dev SWIFT_OPTIMIZATION_LEVEL=-O \
  SWIFT_COMPILATION_MODE=wholemodule GCC_OPTIMIZATION_LEVEL=s ENABLE_TESTABILITY=NO "${signing[@]}" build | tail -1
SRC=$DD/Build/Products/Debug/Hobola.app
mkdir -p "$PERF_DIR/builds"; rm -rf "$DST"; cp -R "$SRC" "$DST"
ENT=$PERF_DIR/builds/$NAME.entitlements
codesign -d --entitlements :- "$SRC" > "$ENT" 2>/dev/null
if [ "$PERF_SIGN_IDENTITY" = "-" ]; then
  # An ad-hoc app with the hardened runtime has no team, so it may only load
  # its own frameworks (Sparkle) with library validation off. The dyld
  # variables let a test run load the Core Audio call logger.
  for key in com.apple.security.cs.disable-library-validation com.apple.security.cs.allow-dyld-environment-variables; do
    /usr/libexec/PlistBuddy -c "Delete :$key" "$ENT" >/dev/null 2>&1 || true
    /usr/libexec/PlistBuddy -c "Add :$key bool true" "$ENT"
  done
fi
printf '"CFBundleDisplayName" = "Hobola Perf";\n"CFBundleName" = "Hobola Perf";\n' > "$DST/Contents/Resources/en.lproj/InfoPlist.strings"
plutil -replace CFBundleDisplayName -string "Hobola Perf" "$DST/Contents/Info.plist"
codesign --force --sign "$PERF_SIGN_IDENTITY" --options runtime --entitlements "$ENT" "$DST" 2>&1 \
  | grep -v 'replacing existing signature' || true
"$PERF_REPO/scripts/check-launch.sh" "$DST"
echo "staged $DST"
