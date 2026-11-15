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

## A newer release while one waits

Sparkle installs only the release it downloaded. When a newer one has come
out since, the relaunched app goes on to it.

```sh
scripts/perf/update-test/make_feed.sh 1001 1 1002
touch "$UT/hold"                                  # 1002 downloads and waits
open "$UT/Applications/Hobola Update Test.app"
# once app.log says 1002 is ready:
scripts/perf/update-test/add_to_feed.sh 1003      # the app reads the feed every 10 s
```

- **Asked:** `touch "$UT/click"` is a click on the update button. With the
  hold file still there, it installs 1002 at once, relaunches, downloads
  1003 and installs that at once too.
- **Idle:** instead, `rm "$UT/hold"`. It installs 1002 when idle, relaunches,
  downloads 1003 and installs that once idle again.

Either way it ends on 1003, and app.log shows "relaunched into a release
that's behind".

If the release a click was going on to can't be had (delete 1003's zip after
`add_to_feed.sh 1003`), the follow-up stops and the next release waits for
idle as usual: `add_to_feed.sh 1004`, then `touch "$UT/check"` for Sparkle's
hourly check; 1004 downloads and waits on the hold.
