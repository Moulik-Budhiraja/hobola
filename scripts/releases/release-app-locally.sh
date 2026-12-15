#!/usr/bin/env bash
# Releases the Mac app from this Mac instead of the org's macOS runner, with
# the same build and publish steps. For when the runner isn't available.
#
#   APPLE_ISSUER_ID=<issuer id> scripts/releases/release-app-locally.sh <version>
#
# Uses the Developer ID and notary key in HOBOLA_SIGNING_DIR, the
# Sparkle key in the login keychain, and `ssh $HOBOLA_DEPLOY_HOST`.
set -euo pipefail
version=${1:?version}
: "${APPLE_ISSUER_ID:?}"
root=/root/hosting/production/hobola
origin=${HOBOLA_SERVER_URL:?}
config=${HOBOLA_SIGNING_DIR:-$HOME/.config/hobola-release}
cd "$(git rev-parse --show-toplevel)"
python3 scripts/releases/release.py check-origin "$origin"
: "${HOBOLA_BUNDLE_ID:?}"
: "${HOBOLA_DEPLOY_HOST:?}" "${HOBOLA_SPARKLE_KEY:?}" "${HOBOLA_TEAM_ID:?}"
[[ -z $(git status --porcelain) ]] || { echo "Commit first, so the release matches a commit" >&2; exit 1; }

feed=$(mktemp)
status=$(curl --silent --max-time 30 -o "$feed" -w '%{http_code}' "$origin/appcast.xml")
if [[ $status == 404 ]]; then
  printf '<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel></channel></rss>' > "$feed"
elif [[ $status != 200 ]]; then
  echo "Couldn't read the live feed ($status)" >&2
  exit 1
fi
build=$(python3 scripts/releases/release.py next-build "$feed" "$version")

keys=("$config"/AuthKey_*.p8)
key_file=${keys[0]}
[[ -f $key_file && ${#keys[@]} == 1 ]] || { echo "Expected one AuthKey_*.p8 in $config" >&2; exit 1; }
repo_root=$(git rev-parse --show-toplevel)
sparkle=$(find "$repo_root/.build" "$repo_root/build" "$repo_root/../../../build/SourcePackages/artifacts" \
  -name generate_keys -type f -print -quit 2>/dev/null || true)
[[ -n $sparkle ]] || { echo "Build the app once so Sparkle's generate_keys is downloaded" >&2; exit 1; }
# generate_keys won't write over an existing file, so it gets a fresh folder.
sparkle_tmp_dir=$(mktemp -d)
sparkle_tmp="$sparkle_tmp_dir/private-key"
trap 'rm -rf "$sparkle_tmp_dir" "$feed"' EXIT
"$sparkle" --account hobola-github-actions -x "$sparkle_tmp" >/dev/null

APPLE_CERTIFICATE_BASE64=$(base64 -i "$config/developer-id.p12" | tr -d '\n') \
APPLE_CERTIFICATE_PASSWORD=$(tr -d '\n' < "$config/certificate-password") \
APPLE_API_KEY_BASE64=$(base64 -i "$key_file" | tr -d '\n') \
APPLE_KEY_ID=$(basename "$key_file" .p8 | sed 's/^AuthKey_//') \
SPARKLE_PRIVATE_KEY=$(tr -d '\n' < "$sparkle_tmp") \
  scripts/releases/build-app.sh "$version" "$build"

sha=$(git rev-parse HEAD)
printf '{"version": "%s", "source_sha": "%s", "event_tag": "app/v%s", "target_tag": "app/v%s", "rollback": false}' \
  "$version" "$sha" "$version" "$version" > dist/release.json
stage="$root/incoming/local-app-$version-$build"
# shellcheck disable=SC2029
ssh "$HOBOLA_DEPLOY_HOST" "mkdir -p '$stage'"
scp -q dist/*.dmg dist/appcast.xml dist/release.json scripts/releases/release.py "$HOBOLA_DEPLOY_HOST:$stage/"
# shellcheck disable=SC2029
ssh "$HOBOLA_DEPLOY_HOST" "python3 '$stage/release.py' publish '$stage' '$root/updates/public' '$origin' && rm -rf '$stage'"
echo "Published $version (build $build). Tag this commit app/v$version so the history matches."
