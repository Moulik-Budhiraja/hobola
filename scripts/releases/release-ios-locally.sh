#!/usr/bin/env bash
# Builds the iPhone app, with its Live Activity, watch app and complication,
# on this Mac and publishes it for /download/ios,
# where Safari on the phone installs it.
#
#   scripts/releases/release-ios-locally.sh <version>
#
# Signs with Xcode's automatic development signing, so this Mac's Xcode has to
# be signed in to the team, and the app installs only on devices registered to
# it. Uses `ssh $HOBOLA_DEPLOY_HOST`. The server has to be a version that serves .ipa files.
# HOBOLA_BUILD_ONLY=1 stops before publishing and leaves the files in
# .build/ios-release/publish.
set -euo pipefail
version=${1:?version}
[[ $version =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] || { echo "Expected an X.Y.Z version" >&2; exit 1; }
team=${HOBOLA_TEAM_ID:?}
root=/root/hosting/production/hobola
origin=${HOBOLA_SERVER_URL:?}
cd "$(git rev-parse --show-toplevel)"
python3 scripts/releases/release.py check-origin "$origin"
: "${HOBOLA_BUNDLE_ID:?}"
if [[ ${HOBOLA_BUILD_ONLY:-0} != 1 ]]; then : "${HOBOLA_DEPLOY_HOST:?}"; fi
[[ -z $(git status --porcelain) ]] || { echo "Commit first, so the release matches a commit" >&2; exit 1; }

# iOS only needs the build to differ, so the time does.
build=$(date -u +%Y%m%d%H%M)
work=.build/ios-release
rm -rf "$work"
mkdir -p "$work/publish"

xcodegen generate
xcodebuild archive -project Hobola.xcodeproj -scheme HobolaPhone -configuration Release \
  -destination 'generic/platform=iOS' -archivePath "$work/Hobola.xcarchive" \
  -derivedDataPath "$work/DerivedData" -allowProvisioningUpdates \
  DEVELOPMENT_TEAM="$team" HOBOLA_BUNDLE_ID="$HOBOLA_BUNDLE_ID" HOBOLA_SERVER_URL="$origin" \
  MARKETING_VERSION="$version" CURRENT_PROJECT_VERSION="$build" \
  | grep -E "error:|ARCHIVE" || true
[[ -d $work/Hobola.xcarchive/Products/Applications/Hobola.app ]] || { echo "Archive failed" >&2; exit 1; }

cat > "$work/export.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>method</key>
	<string>debugging</string>
	<key>signingStyle</key>
	<string>automatic</string>
	<key>teamID</key>
	<string>$team</string>
	<key>thinning</key>
	<string>&lt;none&gt;</string>
</dict>
</plist>
PLIST
xcodebuild -exportArchive -archivePath "$work/Hobola.xcarchive" -exportPath "$work/export" \
  -exportOptionsPlist "$work/export.plist" -allowProvisioningUpdates \
  | grep -E "error:|EXPORT" || true
[[ -f $work/export/Hobola.ipa ]] || { echo "Export failed" >&2; exit 1; }

# The profile inside lists the team's devices, so the name can't be guessed.
name="Hobola-iOS-v$version-build$build-$(openssl rand -hex 12)"
cp "$work/export/Hobola.ipa" "$work/publish/$name.ipa"
python3 - "$work/Hobola.xcarchive/Products/Applications/Hobola.app/Info.plist" "$work/publish" "$name" "$origin" "$(git rev-parse HEAD)" <<'PYCODE'
import datetime, json, pathlib, plistlib, sys
info_path, publish, name, origin, source_sha = sys.argv[1:]
info = plistlib.loads(pathlib.Path(info_path).read_bytes())
publish = pathlib.Path(publish)
# What iOS reads to install the app.
manifest = {'items': [{
    'assets': [{'kind': 'software-package', 'url': f'{origin}/releases/{name}.ipa'}],
    'metadata': {
        'bundle-identifier': info['CFBundleIdentifier'],
        'bundle-version': info['CFBundleShortVersionString'],
        'kind': 'software',
        'title': info['CFBundleDisplayName'],
    },
}]}
(publish / f'{name}.plist').write_bytes(plistlib.dumps(manifest))
# What the download page reads.
(publish / 'ios.json').write_text(json.dumps({
    'version': info['CFBundleShortVersionString'],
    'build': info['CFBundleVersion'],
    'date': datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
    'manifest': f'{origin}/releases/{name}.plist',
    'bytes': (publish / f'{name}.ipa').stat().st_size,
    'source_sha': source_sha,
}) + '\n')
PYCODE

if [[ ${HOBOLA_BUILD_ONLY:-0} == 1 ]]; then
  echo "Built $work/publish/$name.ipa"
  exit 0
fi

public="$root/updates/public"
stage="$root/incoming/local-ios-$version-$build"
# shellcheck disable=SC2029
ssh "$HOBOLA_DEPLOY_HOST" "mkdir -p '$stage' '$public/releases'"
scp -q "$work/publish/$name.ipa" "$work/publish/$name.plist" "$work/publish/ios.json" "$HOBOLA_DEPLOY_HOST:$stage/"
# The page starts offering the new build when ios.json moves into place, and
# older builds go once it has.
# shellcheck disable=SC2029
ssh "$HOBOLA_DEPLOY_HOST" "set -e
  install -m 644 '$stage/$name.ipa' '$stage/$name.plist' '$public/releases/'
  install -m 644 '$stage/ios.json' '$public/.ios.json.new'
  mv '$public/.ios.json.new' '$public/ios.json'
  find '$public/releases' -maxdepth 1 -name 'Hobola-iOS-*' ! -name '$name.*' -delete
  rm -rf '$stage'"

curl --fail --silent --show-error --max-time 30 -o /dev/null "$origin/releases/$name.plist"
size=$(curl --fail --silent --show-error --max-time 30 --head "$origin/releases/$name.ipa" | awk 'tolower($1) == "content-length:" {print $2}' | tr -d '\r')
[[ $size == $(stat -f %z "$work/publish/$name.ipa") ]] || { echo "The published app is the wrong size ($size)" >&2; exit 1; }
echo "Published $version (build $build). Install it from $origin/download/ios on the phone."
