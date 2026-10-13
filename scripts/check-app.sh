#!/bin/bash
# Checks the Mac app's source for code the compiler can't catch.
#
# AVAudioEngine raises Objective-C exceptions, which Swift can neither
# declare nor catch. One that unwinds through Swift corrupts the runtime and
# crashes the app later, somewhere unrelated. So the engine is only used in
# AudioCapture.swift on the Mac and SpeechRecorder.swift on the iPhone and
# watch, where every call goes through HBLCatchException.
set -euo pipefail

root="${1:-$(dirname "$0")/..}"
pattern='AVAudioEngine|AVAudioNode|AVAudioInputNode|AVAudioOutputNode|AVAudioMixerNode|AVAudioPlayerNode|installTap|removeTap|inputNode|outputNode|mainMixerNode'

if matches=$(grep -rnE "$pattern" "$root/Hobola" "$root/Shared" "$root/iPhone" "$root/Watch" --include='*.swift' | grep -vE '/(AudioCapture|SpeechRecorder)\.swift:'); then
    echo "AVAudioEngine used outside AudioCapture.swift and SpeechRecorder.swift, where its exceptions aren't caught:" >&2
    echo "$matches" >&2
    exit 1
fi
echo "App source checks passed."
