#!/bin/bash
# wait.sh <run>: waits for the run's app to quit, then prints its totals.
source "$(dirname "$0")/env.sh"
RUN=$PERF_DIR/runs/$1
sleep 5
while pgrep -f 'Hobola Perf.app/Contents/MacOS/Hobola' >/dev/null; do sleep 3; done
echo "finished $(date)" >> "$RUN/info.txt"
grep '^SUMMARY' "$RUN/hangs.log"
