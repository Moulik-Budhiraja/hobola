#!/bin/zsh
# make_variant.sh <out dir> <build number> <hidden 0|1>: a copy of the Debug
# build as "Hobola Update Test" with this build number, the local feed and
# the test key, set to call itself idle after 20 s without speech.
set -e
source "${0:A:h}/env.sh"
OUT=$1; BUILD=$2; HIDDEN=$3
APP="$OUT/Hobola Update Test.app"
mkdir -p "$OUT" "$UT/data"; rm -rf "$APP"
ditto "$UT_SRC" "$APP"
codesign -d --entitlements - --xml "$UT_SRC" > "$UT/entitlements.plist" 2>/dev/null
if [[ $PERF_SIGN_IDENTITY == - ]]; then
  # Ad-hoc signed with the hardened runtime, it may only load its own
  # Sparkle with library validation off, as in build.sh.
  /usr/libexec/PlistBuddy -c "Delete :com.apple.security.cs.disable-library-validation" "$UT/entitlements.plist" >/dev/null 2>&1 || true
  /usr/libexec/PlistBuddy -c "Add :com.apple.security.cs.disable-library-validation bool true" "$UT/entitlements.plist"
fi
mv "$APP/Contents/MacOS/Hobola" "$APP/Contents/MacOS/Hobola Update Test"
P="$APP/Contents/Info.plist"
pb() { /usr/libexec/PlistBuddy -c "$1" "$P"; }
pb "Set :CFBundleExecutable Hobola Update Test"
pb "Set :CFBundleIdentifier dev.moulik.hobola.updatetest"
pb "Set :CFBundleName Hobola Update Test"
pb "Set :CFBundleDisplayName Hobola Update Test"
pb "Set :CFBundleVersion $BUILD"
pb "Set :SUFeedURL http://127.0.0.1:$UT_PORT/appcast.xml"
pb "Set :SUPublicEDKey $(cat "$UT/keys/public.key")"
pb "Delete :LSHasLocalizedDisplayName" 2>/dev/null || true
pb "Delete :CFBundleURLTypes" 2>/dev/null || true
rm -f "$APP/Contents/Resources/en.lproj/InfoPlist.strings"
pb "Add :LSEnvironment dict"
env_add() { pb "Add :LSEnvironment:$1 string $2"; }
env_add HOBOLA_DATA_DIR "$UT/data"
env_add HOBOLA_OFFLINE 1
env_add HOBOLA_SERVER http://127.0.0.1:9
env_add HOBOLA_QUIET 1
env_add HOBOLA_UPDATE_TEST 1
env_add HOBOLA_STDIO_LOG "$UT/app.log"
env_add HOBOLA_UPDATE_QUIET_SECONDS 20
env_add HOBOLA_UPDATE_AWAY_SECONDS 0
env_add HOBOLA_UPDATE_CHECK_SECONDS 5
env_add HOBOLA_UPDATE_HOLD_FILE "$UT/hold"
env_add HOBOLA_UPDATE_CLICK_FILE "$UT/click"
env_add HOBOLA_UPDATE_CHECK_FILE "$UT/check"
env_add HOBOLA_UPDATE_FEED_SECONDS 10
[[ $HIDDEN == 1 ]] && env_add HOBOLA_LAUNCH_HIDDEN 1
codesign --force --sign "$PERF_SIGN_IDENTITY" --options runtime \
  --entitlements "$UT/entitlements.plist" --timestamp=none "$APP"
codesign --verify --deep --strict "$APP"
"$PERF_REPO/scripts/check-launch.sh" "$APP"
echo "made $APP build $BUILD hidden=$HIDDEN"
