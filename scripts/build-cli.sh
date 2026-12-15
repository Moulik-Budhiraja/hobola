#!/bin/bash
# Builds the hobola command in cli/ and puts it in the app at
# Contents/Helpers/hobola, signed like the app. Xcode runs this as a build
# phase of the Hobola target. The command is Rust, so it starts in a
# millisecond and reads what it needs from its index without loading the app.
set -euo pipefail

export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
if ! command -v cargo >/dev/null; then
    echo "error: Building Hobola needs Rust for the hobola command. Install it from https://rustup.rs." >&2
    exit 1
fi

cd "$SRCROOT/cli"
export HOBOLA_APP_DOMAIN="$PRODUCT_BUNDLE_IDENTIFIER"
export HOBOLA_SERVER_URL
# Xcode's compiler settings are for its own compilers, not the ones cargo runs.
unset LD CC CXX LIBRARY_PATH CPATH
export SDKROOT="${SDKROOT:-$(xcrun --sdk macosx --show-sdk-path)}"
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.4}"

built=()
for arch in ${ARCHS:-arm64}; do
    case $arch in
        arm64) triple=aarch64-apple-darwin ;;
        x86_64) triple=x86_64-apple-darwin ;;
        *) echo "error: The hobola command can't be built for $arch." >&2; exit 1 ;;
    esac
    cargo build --release --locked --target "$triple"
    built+=("target/$triple/release/hobola")
done

helpers="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers"
mkdir -p "$helpers"
rm -f "$helpers/hobola"
lipo -create "${built[@]}" -output "$helpers/hobola"

# Signed before the app, as code inside a bundle has to be. Release builds
# sign it again with the Developer ID in scripts/releases/build-app.sh.
if [[ ${CODE_SIGNING_ALLOWED:-YES} == YES && -n ${EXPANDED_CODE_SIGN_IDENTITY:-} ]]; then
    # shellcheck disable=SC2086
    codesign --force --sign "$EXPANDED_CODE_SIGN_IDENTITY" --options runtime ${OTHER_CODE_SIGN_FLAGS:-} "$helpers/hobola"
fi
