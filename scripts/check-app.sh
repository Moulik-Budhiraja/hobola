#!/bin/bash
# Checks the Mac app's source for code the compiler can't catch.
#
# AVAudioEngine raises Objective-C exceptions, which Swift can neither
# declare nor catch. One that unwinds through Swift corrupts the runtime and
# crashes the app later, somewhere unrelated. So the engine is only used in
# AudioCapture.swift, where every call goes through HBLCatchException.
set -euo pipefail

source_dir="${1:-$(dirname "$0")/..}/Hobola"
pattern='AVAudioEngine|AVAudioNode|AVAudioInputNode|AVAudioOutputNode|AVAudioMixerNode|AVAudioPlayerNode|installTap|removeTap|inputNode|outputNode|mainMixerNode'

if matches=$(grep -rnE "$pattern" "$source_dir" --include='*.swift' | grep -v '/AudioCapture.swift:'); then
    echo "AVAudioEngine used outside AudioCapture.swift, where its exceptions aren't caught:" >&2
    echo "$matches" >&2
    exit 1
fi
echo "App source checks passed."
