# Local-only settings for the test notes server. Sourced by the other scripts.
# Nothing here is a real secret: the Google values are dummies, so web sign-in
# doesn't work, but every /api/mac route and tRPC call with the device token does.
# The server runs from a copy of the repo's web/ in $PERF_DIR/server (setup.sh).
source "$(dirname "${BASH_SOURCE[0]:-$0}")/../env.sh"
export SERVER_DIR="$PERF_DIR/server"
export SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
export WEB_DIR="$SERVER_DIR/web"
export DATA_DIR="$SERVER_DIR/data"
export PORT=3917
export HOST=127.0.0.1

export DATABASE_URL="file:$DATA_DIR/hobola.db"
export HOLDING_DIR="$DATA_DIR/holding"
export RELEASES_DIR="$DATA_DIR/releases"
export AUTH_SECRET="local-only-O7Z5FfwNIPk24lqlidtiN/BBbdgKLkG7FCDd7HnkCmU="
export AUTH_GOOGLE_ID="local-dummy-google-id"
export AUTH_GOOGLE_SECRET="local-dummy-google-secret"
export AUTH_URL="http://$HOST:$PORT"
export AUTH_TRUST_HOST=true
export ALLOWED_EMAIL_DOMAIN=proletic.co
export NEXT_TELEMETRY_DISABLED=1

# The Dev Mac's bearer token. Fixed, so a reset gives the same one back.
export LOCAL_MAC_TOKEN="Wd024Zh45VZ88g-vdEQlb93Dw8OJyxpBxDHuHRZ3NfiRZdgA"
