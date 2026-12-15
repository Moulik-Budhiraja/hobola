#!/usr/bin/env bash
# One-time setup for tag releases. Run it yourself on your Mac:
#
#   APPLE_ISSUER_ID=<issuer id> scripts/releases/setup-github.sh
#
# It creates the GitHub "production" environment for HOBOLA_REPO, allowed
# to deploy only from app/ and server/ release tags, and fills its secrets from
# the local signing directory:
#
#   ~/.config/hobola-release/developer-id.p12, certificate-password,
#   AuthKey_<key id>.p8, the Sparkle key in the login keychain (account
#   hobola-github-actions), and a new deploy key for the deploy host that only GitHub uses.
#
# Nothing is printed. Rerunning it replaces the secrets.
set -euo pipefail
repo=${HOBOLA_REPO:?Set HOBOLA_REPO to the destination owner/repo}
env=production
config=${HOBOLA_SIGNING_DIR:-$HOME/.config/hobola-release}
: "${HOBOLA_DEPLOY_HOST:?}" "${HOBOLA_BUNDLE_ID:?}" "${HOBOLA_TEAM_ID:?}" "${HOBOLA_SPARKLE_KEY:?}"
python3 "$(dirname "$0")/release.py" check-origin "${HOBOLA_SERVER_URL:?}"
: "${APPLE_ISSUER_ID:?Set APPLE_ISSUER_ID (App Store Connect → Users and Access → Integrations → Keys)}"
keys=("$config"/AuthKey_*.p8)
key_file=${keys[0]}
[[ -f $key_file && ${#keys[@]} == 1 ]] || { echo "Expected one AuthKey_*.p8 in $config" >&2; exit 1; }
key_id=$(basename "$key_file" .p8 | sed 's/^AuthKey_//')
repo_root=$(git rev-parse --show-toplevel)
sparkle=$(find "$repo_root/.build" "$repo_root/build" "$repo_root/../../../build/SourcePackages/artifacts" \
  -name generate_keys -type f -print -quit 2>/dev/null || true)
[[ -n $sparkle ]] || { echo "Build the app once so Sparkle's generate_keys is downloaded" >&2; exit 1; }

echo "Creating the $env environment"
gh api -X PUT "repos/$repo/environments/$env" --input - >/dev/null <<JSON
{"deployment_branch_policy": {"protected_branches": false, "custom_branch_policies": true}}
JSON
existing=$(gh api "repos/$repo/environments/$env/deployment-branch-policies" --jq '.branch_policies[].name')
for pattern in 'app/v*' 'app/rollback/*/to/v*' 'server/v*'; do
  grep -qxF "$pattern" <<<"$existing" || gh api -X POST "repos/$repo/environments/$env/deployment-branch-policies" \
    -f name="$pattern" -f type=tag >/dev/null
done

echo "Adding a deploy key for the deploy host"
deploy_key="$HOME/.config/hobola-release/${repo//\//-}/deploy_ed25519"
mkdir -p "$(dirname "$deploy_key")"
chmod 700 "$(dirname "$deploy_key")"
[[ -f $deploy_key ]] || ssh-keygen -q -t ed25519 -N '' -C hobola-github-actions -f "$deploy_key"
public=$(cat "$deploy_key.pub")
# shellcheck disable=SC2029
ssh "$HOBOLA_DEPLOY_HOST" "grep -qF '$public' ~/.ssh/authorized_keys || echo 'restrict $public' >> ~/.ssh/authorized_keys"
host=$(ssh -G "$HOBOLA_DEPLOY_HOST" | awk '/^hostname /{print $2}')
user=$(ssh -G "$HOBOLA_DEPLOY_HOST" | awk '/^user /{print $2}')

for variable in HOBOLA_SERVER_URL HOBOLA_BUNDLE_ID HOBOLA_TEAM_ID HOBOLA_SPARKLE_KEY; do
  gh variable set "$variable" --repo "$repo" --body "${!variable}"
done

echo "Setting secrets"
set_secret() { gh secret set "$1" --repo "$repo" --env "$env" >/dev/null; }
base64 -i "$config/developer-id.p12" | tr -d '\n' | set_secret APPLE_CERTIFICATE_BASE64
tr -d '\n' < "$config/certificate-password" | set_secret APPLE_CERTIFICATE_PASSWORD
base64 -i "$key_file" | tr -d '\n' | set_secret APPLE_API_KEY_BASE64
printf '%s' "$key_id" | set_secret APPLE_KEY_ID
printf '%s' "$APPLE_ISSUER_ID" | set_secret APPLE_ISSUER_ID
sparkle_tmp_dir=$(mktemp -d)
sparkle_tmp="$sparkle_tmp_dir/private-key"
trap 'rm -f "$sparkle_tmp"; rmdir "$sparkle_tmp_dir"' EXIT
"$sparkle" --account hobola-github-actions -x "$sparkle_tmp" >/dev/null
tr -d '\n' < "$sparkle_tmp" | set_secret SPARKLE_PRIVATE_KEY
set_secret DEPLOY_SSH_KEY < "$deploy_key"
ssh-keyscan -t ed25519 "$host" 2>/dev/null | set_secret DEPLOY_KNOWN_HOSTS
printf '%s@%s' "$user" "$host" | set_secret RS_HOST

echo "Done. Tag main with app/vX.Y.Z or server/vX.Y.Z to release."
