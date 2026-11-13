# Paths for the idle-update test. The installed copy is "Hobola Update Test"
# (dev.moulik.hobola.updatetest), a Debug build, so it never calls the
# keychain, and HOBOLA_SERVER_TOKEN is left unset so it stays signed out.
source "$(dirname "${BASH_SOURCE[0]:-$0}")/../env.sh"
export UT="$PERF_DIR/update-test"
# The Debug build both versions are made from (scripts/perf/build.sh fix).
export UT_SRC="${UT_SRC:-$PERF_DIR/dd-fix/Build/Products/Debug/Hobola.app}"
export UT_SIGN_UPDATE="${UT_SIGN_UPDATE:-$PERF_DIR/dd-fix/SourcePackages/artifacts/sparkle/Sparkle/bin/sign_update}"
export UT_PORT="${UT_PORT:-8781}"
