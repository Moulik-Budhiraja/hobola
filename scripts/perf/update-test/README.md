# Idle update test

Checks that a downloaded update installs on its own once Hobola is idle, and
not before, against a local Sparkle feed.

```sh
scripts/perf/build.sh fix                         # the Debug build both versions come from
source scripts/perf/update-test/env.sh
mkdir -p "$UT/keys" && swift scripts/perf/update-test/genkey.swift "$UT/keys"
scripts/perf/update-test/make_feed.sh 1001 1 1002    # installs 1001 (hidden), feeds 1002
python3 -I -m http.server $UT_PORT --bind 127.0.0.1 --directory "$UT/feed" &
touch "$UT/hold"                                  # counts as busy while it exists
open "$UT/Applications/Hobola Update Test.app"
swiftc scripts/perf/update-test/watch.swift -o "$UT/watch" && "$UT/watch" > "$UT/watch.log" &
```

With the hold file present the app logs that it's waiting and stays on 1001.
Remove it and, about 20 s later, it installs 1002 and relaunches. app.log
shows the updater's steps, and watch.log shows every window the app or
Sparkle's helpers put up and every change of front app. Then run it again
with the window showing (hidden 0) to check the relaunch brings it back.
