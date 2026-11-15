# Helium meeting-page runbook (BCU display)

Opens a fake web meeting in Helium (`net.imput.helium`) on the
background-computer-use display: one window with the meeting tab and some
filler tabs, plus two windows of filler tabs. Everything is served from
127.0.0.1, so nothing leaves the machine.

`$CF` below is this folder (scripts/perf/callfix). The built app and
binaries go to `$PERF_DIR/callfix`.

## Before you start

- **The browser opens the default microphone.** The page calls
  `getUserMedia({audio: true})`, so Helium takes whatever input macOS (or
  Helium's own microphone setting) has as default. Bluetooth headphones switch into call
  mode when their mic opens. Run this when the
  default input is MacBook Pro Microphone, or pick it in Helium at
  `chrome://settings/content/microphone` first.
- **Any running Hobola with Accessibility will count this as a call.** The
  meeting tab's title, `Meet - hob-fakecall-test`, makes
  `MeetingPages.service(title:)` return "Google Meet". The installed
  /Applications/Hobola.app knows Helium, so quit it, or expect it to
  record a "Google Meet" call. For a dry run of the browser side that no
  detector counts, open `meet.html?control` instead: same page, but the
  title is "Mic check control page", which matches no rule.
- BCU steps flicker the front app for 10-40 ms each (its focus guard logs
  this), so batch steps and keep the count low.

## 1. Serve the pages

```sh
$CF/serve.sh 3918        # any free port; 3917 is taken
```

Meeting page `http://127.0.0.1:3918/meet.html`; fillers
`http://127.0.0.1:3918/filler-01.html` … `filler-18.html`.

## 2. Open the windows (BCU tools)

1. `status`. Helium should be listed as the default browser.
2. Window A: `open_window app="Helium"`, then
   `navigate url="http://127.0.0.1:3918/meet.html"`. Then add filler tabs:
   for each of `filler-01` … `filler-04`, `press_key key="t" modifiers=["cmd"]`
   then `navigate` to that URL. Finish by clicking the first tab in the tab
   strip (`RadioButton(TabButton) "Meet - hob-fakecall-test"`) so the meeting
   is the front tab.
3. Window B: `open_window app="Helium"`, `navigate` to `filler-05`, then
   cmd-T + `navigate` for `filler-06` … `filler-11`.
4. Window C: the same with `filler-12` … `filler-18`.

`get_window_state` on window A should show:

```
[6]  TextField "Address and search bar" value="127.0.0.1:3918/meet.html"
[16] WebArea "Meet - hob-fakecall-test"
[19] Button "Join"
[21] TabGroup
  [22] RadioButton(TabButton) "Meet - hob-fakecall-test" value="1" [selected …]
```

That's the shape `BrowserTabs.windowTabs` reads: an `AXTabGroup` of
`AXRadioButton`s with titles, `AXValue` 1 on the selected one, and an
address field whose description contains "address".

## 3. Join and answer the microphone prompt

1. In window A, `click` the `Button "Join"` element.
2. `get_window_state`. Helium's permission bubble shows up as a popup listed
   after the window's elements, with buttons like "Allow while visiting the
   site", "Allow this time" and "Never allow".
3. `click` **"Allow this time"** (the one-time option, so nothing is
   saved). The bubble closes and the page shows
   `In call on <device name> · N s`.

## 4. Confirm Helium marks the tab as using the microphone

- `get_window_state` on window A: the meeting tab's title or description
  should now include "Microphone recording" (Chromium adds it while a tab
  records). That's what `BrowserTabs.usesMicrophone` looks for.
- In a shell:

  ```sh
  $CF/bin/halcheck --bundle net.imput.helium
  ```

  One Helium process (usually a `net.imput.helium.helper`, RESP = the main
  Helium pid) should show `IN 1`. With no mic in use it looks like this
  (captured during validation):

  ```
  OBJ   PID    RESP   IN OUT BUNDLE ID                                    NAME
  130   75117  74912  0  0   net.imput.helium.helper                      Helium Helper (Aperitif)
  131   75118  74912  0  0   net.imput.helium.helper                      Helium Helper (Aperitif)
  132   74912  74912  0  0   net.imput.helium                             Helium
  ```

## 5. End the call, close everything, clean up

1. To end the call but keep the tab, `click` the page's `Button "Leave"`
   (stops the tracks). Otherwise just close the windows.
2. `release_window` windows A, B and C. `list_windows` should say none.
3. `halcheck --bundle net.imput.helium` should show `IN 0` for every Helium
   process.
4. Permission: "Allow this time" isn't saved. To make sure, open one more
   BCU window, `navigate` to
   `chrome://settings/content/siteDetails?site=http%3A%2F%2F127.0.0.1%3A3918`,
   and check Microphone says "Ask (default)". If it says Allow, set it back
   to Ask or click "Reset permissions", then `release_window`.
5. Stop the server (Ctrl-C in its shell, or
   `pkill -f "http.server 3918 --bind 127.0.0.1"`).
6. Optional: the visits stay in Helium's history; delete the
   `127.0.0.1:3918` entries from `chrome://history` if you want them gone.
