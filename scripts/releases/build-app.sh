#!/usr/bin/env bash
# Builds, signs and notarizes Hobola, then writes dist/Hobola-v<version>-build<build>.dmg
# and a one-item Sparkle appcast for it. Run from the repository root:
#
#   scripts/releases/build-app.sh <version> <build>
#
# Secrets come from the environment (GitHub's production environment in CI):
# APPLE_CERTIFICATE_BASE64, APPLE_CERTIFICATE_PASSWORD (Developer ID .p12),
# APPLE_API_KEY_BASE64, APPLE_KEY_ID, APPLE_ISSUER_ID (App Store Connect key for
# notarization), SPARKLE_PRIVATE_KEY. HOBOLA_SIGN_ONLY=1 stops after signing,
# without notarizing or writing the feed.
set -euo pipefail
release_version=${1:?version}
release_build=${2:?build number}
sign_only=${HOBOLA_SIGN_ONLY:-0}
: "${APPLE_CERTIFICATE_BASE64:?}" "${APPLE_CERTIFICATE_PASSWORD:?}"
if [[ $sign_only != 1 ]]; then
  : "${APPLE_API_KEY_BASE64:?}" "${APPLE_KEY_ID:?}" "${APPLE_ISSUER_ID:?}" "${SPARKLE_PRIVATE_KEY:?}"
fi
public_key=${HOBOLA_SPARKLE_KEY:?}
origin=${HOBOLA_SERVER_URL:?}
team=${HOBOLA_TEAM_ID:?}
bundle=${HOBOLA_BUNDLE_ID:?}
python3 "$(dirname "$0")/release.py" check-origin "$origin"

secret_dir=$(mktemp -d)
keychain="$secret_dir/release.keychain-db"
keychain_password=$(openssl rand -hex 24)
original_keychains=()
while IFS= read -r existing; do
  original_keychains+=("$existing")
done < <(security list-keychains -d user | sed 's/^[[:space:]]*"//; s/"$//')
cleanup() {
  security list-keychains -d user -s "${original_keychains[@]}" >/dev/null 2>&1 || true
  security delete-keychain "$keychain" >/dev/null 2>&1 || true
  rm -rf "$secret_dir"
}
trap cleanup EXIT

# A throwaway keychain with only the Developer ID identity.
printf '%s' "$APPLE_CERTIFICATE_BASE64" | base64 --decode > "$secret_dir/signing.p12"
security create-keychain -p "$keychain_password" "$keychain"
security set-keychain-settings -lut 21600 "$keychain"
security unlock-keychain -p "$keychain_password" "$keychain"
security import "$secret_dir/signing.p12" -k "$keychain" -P "$APPLE_CERTIFICATE_PASSWORD" -T /usr/bin/codesign -T /usr/bin/security >/dev/null
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$keychain_password" "$keychain" >/dev/null
security list-keychains -d user -s "$keychain" "${original_keychains[@]}"
identity=$(security find-identity -v -p codesigning "$keychain" | awk -v team="$team" '/"Developer ID Application:/ && index($0, "(" team ")") {print $2}')
[[ $identity =~ ^[[:xdigit:]]{40}$ ]] || { echo "Expected one Developer ID identity" >&2; exit 1; }

build=.build/release
rm -rf "$build" dist
mkdir -p "$build" dist
xcodegen generate
xcodebuild archive -project Hobola.xcodeproj -scheme Hobola -configuration Release \
  -destination 'generic/platform=macOS' -archivePath "$build/Hobola.xcarchive" \
  -derivedDataPath "$build/DerivedData" \
  MARKETING_VERSION="$release_version" CURRENT_PROJECT_VERSION="$release_build" ARCHS=arm64 \
  HOBOLA_SERVER_URL="$origin" HOBOLA_SPARKLE_KEY="$public_key" HOBOLA_BUNDLE_ID="$bundle" DEVELOPMENT_TEAM="$team" \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$identity" OTHER_CODE_SIGN_FLAGS="--keychain $keychain --timestamp" \
  | grep -E "error|warning: .*sign|ARCHIVE" || true
app="$build/Hobola.xcarchive/Products/Applications/Hobola.app"
[[ -d $app ]] || { echo "Archive failed" >&2; exit 1; }

# Never publish a rollback built with another installation's bundle ID.
plist="$app/Contents/Info.plist"
[[ $(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$plist") == "$bundle" ]] || exit 1
/usr/libexec/PlistBuddy -c "Set :SUFeedURL $origin/appcast.xml" "$plist"
# Releases always carry the current update key, even rebuilt from older source.
/usr/libexec/PlistBuddy -c "Set :SUPublicEDKey $public_key" "$app/Contents/Info.plist"

# The hobola command, then Sparkle's helpers from the inside out, then the app.
# Source from before the command was its own program has no Helpers folder.
if [[ -e $app/Contents/Helpers/hobola ]]; then
  codesign --force --keychain "$keychain" --sign "$identity" --options runtime --timestamp "$app/Contents/Helpers/hobola"
fi
framework="$app/Contents/Frameworks/Sparkle.framework/Versions/B"
for nested in "$framework/XPCServices/Downloader.xpc" "$framework/XPCServices/Installer.xpc" "$framework/Autoupdate" "$framework/Updater.app"; do
  codesign --force --keychain "$keychain" --sign "$identity" --options runtime --timestamp --preserve-metadata=entitlements "$nested"
done
codesign --force --keychain "$keychain" --sign "$identity" --options runtime --timestamp "$app/Contents/Frameworks/Sparkle.framework"
codesign --force --keychain "$keychain" --sign "$identity" --options runtime --timestamp \
  --entitlements Hobola/Hobola.entitlements "$app"
codesign --verify --deep --strict --verbose=2 "$app"
codesign -d --entitlements - "$app" 2>/dev/null | grep -q audio-input || { echo "Missing microphone entitlement" >&2; exit 1; }

if [[ $sign_only == 1 ]]; then
  echo "Signed $app"
  exit 0
fi

printf '%s' "$APPLE_API_KEY_BASE64" | base64 --decode > "$secret_dir/notary.p8"
notary=(xcrun notarytool submit --key "$secret_dir/notary.p8" --key-id "$APPLE_KEY_ID" --issuer "$APPLE_ISSUER_ID" --wait --output-format json)

ditto -c -k --keepParent "$app" "$build/app.zip"
"${notary[@]}" "$build/app.zip" > "$build/app-notary.json"
python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); assert r["status"] == "Accepted", r' "$build/app-notary.json"
xcrun stapler staple "$app"

dmg="dist/Hobola-v$release_version-build$release_build.dmg"
mkdir -p "$build/dmg-root"
ditto "$app" "$build/dmg-root/Hobola.app"
ln -s /Applications "$build/dmg-root/Applications"
hdiutil create -volname Hobola -srcfolder "$build/dmg-root" -ov -format UDZO "$dmg" >/dev/null
codesign --keychain "$keychain" --sign "$identity" --timestamp "$dmg"
"${notary[@]}" "$dmg" > "$build/dmg-notary.json"
python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); assert r["status"] == "Accepted", r' "$build/dmg-notary.json"
xcrun stapler staple "$dmg"
xcrun stapler validate "$dmg"
spctl --assess --type execute --verbose "$app"

generator=$(find "$build/DerivedData/SourcePackages/artifacts" -type f -name generate_appcast -print -quit)
[[ -n $generator ]] || { echo "Sparkle's generate_appcast is missing" >&2; exit 1; }
printf '%s' "$SPARKLE_PRIVATE_KEY" | "$generator" --ed-key-file - --download-url-prefix "$origin/releases/" dist
echo "Built $dmg"
