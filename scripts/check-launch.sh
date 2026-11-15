#!/bin/bash
# check-launch.sh <app>: refuses a Mac build that would make macOS ask the
# owner for their login password. Run it on every build before launching it.
#
# The released app's keychain items trust only its designated requirement:
# identifier "dev.moulik.hobola", signed by Developer ID Application: Moulik
# Budhiraja (242F463YCQ). Any other build that reads them shows a keychain
# prompt. So a build passes only if it is:
#   1. bundle ID dev.moulik.hobola signed with that Developer ID identity, or
#   2. a build that never calls the keychain: nothing in Contents/MacOS
#      imports a SecItem or SecKeychain function. That covers the main
#      executable and, in a Debug build, Hobola.debug.dylib, which holds the
#      app's code. Debug Mac builds keep their secrets in memory (ServerToken
#      and BeaconKey).
set -euo pipefail

app=${1:?usage: check-launch.sh <app>}
executable="$app/Contents/MacOS/$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$app/Contents/Info.plist")"
requirement=$(codesign -dr - "$app" 2>&1 | sed -n 's/^designated => //p')
details=$(codesign -dvv "$app" 2>&1)
identifier=$(sed -n 's/^Identifier=//p' <<<"$details")
authority=$(sed -n 's/^Authority=//p' <<<"$details" | head -1)
echo "$app"
echo "  identifier: $identifier"
echo "  signed by:  ${authority:-ad-hoc}"
echo "  requirement: ${requirement:-none}"

if [[ $identifier == dev.moulik.hobola && $authority == "Developer ID Application: Moulik Budhiraja (242F463YCQ)" ]] \
    && grep -q 'subject.OU\] = "242F463YCQ"' <<<"$requirement"; then
    echo "OK: rule 1, the released identity, which the keychain items trust."
    exit 0
fi

[[ -f $executable ]] || { echo "REFUSED: no executable at $executable" >&2; exit 1; }
keychain=""
for binary in "$app"/Contents/MacOS/*; do
    [[ -f $binary ]] || continue
    found=$(nm -u "$binary" 2>/dev/null | grep -E '^_Sec(Item|Keychain)' || true)
    [[ -n $found ]] && keychain+="$(basename "$binary"): $(tr '\n' ' ' <<<"$found") "
done
if [[ -z $keychain ]]; then
    echo "OK: rule 2, nothing in Contents/MacOS makes keychain calls."
    exit 0
fi
echo "  keychain calls: $keychain" >&2
echo "REFUSED: not the released identity, and it calls the keychain." >&2
echo "Launching it would show the owner a keychain password prompt. See AGENTS.md." >&2
exit 1
