#!/bin/bash
# Checks the Mac app's source for code the compiler can't catch.
#
# AVAudioEngine must not come back. When the system default changes, such as
# AirPods connecting, it moves onto a device joining the default input and
# output, whatever microphone it was given, which switches AirPods into call
# mode and makes everything playing through them sound terrible. It also
# raises Objective-C exceptions, which Swift can't catch. AudioCapture.swift
# uses an input-only audio unit instead.
set -euo pipefail

source_dir="${1:-$(dirname "$0")/..}/Hobola"
pattern='AVAudioEngine|AVAudioNode|AVAudioInputNode|AVAudioOutputNode|AVAudioMixerNode|AVAudioPlayerNode|installTap|removeTap|inputNode|outputNode|mainMixerNode'

if matches=$(grep -rnE "$pattern" "$source_dir" --include='*.swift' | grep -vE '^[^:]+:[0-9]+:[[:space:]]*///'); then
    echo "AVAudioEngine is used, which takes over AirPods when they connect:" >&2
    echo "$matches" >&2
    exit 1
fi
echo "App source checks passed."
