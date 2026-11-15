# Settings for the timing scripts, sourced by each of them.
#   PERF_DIR            where builds, data copies, runs and the test server live (~/hobola-perf)
#   PERF_SIGN_IDENTITY  code signing identity for test builds: the first Apple
#                       Development identity, or "-" (ad-hoc) when there is none
#   PERF_MIC_UID        the microphone test runs record from (BuiltInMicrophoneDevice)
PERF_REPO="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/../.." && pwd)"
export PERF_REPO
export PERF_DIR="${PERF_DIR:-$HOME/hobola-perf}"
if [ -z "${PERF_SIGN_IDENTITY:-}" ]; then
  PERF_SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development/ {print $2; exit}')"
fi
export PERF_SIGN_IDENTITY="${PERF_SIGN_IDENTITY:--}"
export PERF_MIC_UID="${PERF_MIC_UID:-BuiltInMicrophoneDevice}"
export PERF_APP="$HOME/Applications/Hobola Perf.app"
