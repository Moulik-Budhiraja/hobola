# Command palette

The plan for replacing the sidebar search field with a ⌘K palette. Phases 1 and 2 are built; what each built is under "as built" below. Screens are in the Paper file "Hobola — Unified design" and exported under `design/command-palette/`.

## The model

One list model everywhere, a who/when query on ⌘K, and no search page.

- Every list in the app (People, Home, a note's transcript, the palette) has a highlighted row and the same keys: ↑↓ move, Return does the row's main thing, ⌘K shows its actions, Space or ⌘Y plays its audio.
- ⌘K is that list over everything: people, voices, notes, what was said, settings, commands, spaces.
- ⌘F filters the page you are on. ⌘K searches everything.
- The palette is always two panes, so nothing moves while arrowing: the list on the left, a preview of the selected row on the right.
- Steps (name a voice, merge, a row's actions) happen in the same panel: the field shows the step as a chip and the list becomes that step's choices.

Rejected: a system-wide floating panel or shortcut, results that filter the current page only, results as one stitched transcript, a row-anchored ⌘J menu, a Raycast-style floating action panel.

## Layout

| | |
|---|---|
| Size | 880 × 520, fixed. The main window's minimum width is 980, so it always fits. |
| Position | Centred on the content column, 140 pt from the top of the window. |
| List | 360 wide. Rows are 36 pt. |
| Preview | 520 wide, always present. |
| Behind it | The window is dimmed: 38% black in dark, 20% in light. No blur. |
| Corner, border | 12 pt radius, one hairline, the app's menu surface colour. |
| Motion | None. No row animation, no spinner. |

The dim is there because the palette is wider than the reading column, so rows of the page show at its edges and read as something leaking through. Linear dims its own page for the same reason. Raycast and Spotlight don't, but they float over other apps, where dimming the desktop would be heavy.

What the preview shows:

| Selected row | Preview |
|---|---|
| Now | The live transcript, updating: time column, coloured names, the unfinished line in grey |
| Said line | Two lines before and after it, with speakers and times, the match marked |
| Note | Title, when, who, its opening |
| Person | Sample line, latest notes, recent lines |
| Voice | Sample line, other lines, where it was heard |
| Setting | Its settings group, live |
| Command | Listening status |
| A "no results" row | That looser search's hits |

## Rows

Every row is the same shape: a mark column, one line of text, right-aligned data. The mark column is three faces wide (60 pt) for every row, the same as Home, so there is one left text edge.

| Row | Mark | Text | Data | Return | Actions (⌘K again) |
|---|---|---|---|---|---|
| Now | Face stack | Note title | Blue dot, minutes | Open | As a note |
| Person | Face | Name | Last heard | Open | Play Voice · Rename… · Merge Into… · Mark as Me · Discard Voice |
| Voice | Number | Speaker 46 | Minutes · day | Name | Play Voice · Merge Into… · Discard Voice · Open |
| Note | Face stack; glyph only when it has no named people | Title | Date | Open | Copy as Markdown · Copy Link · Export… · Open in Browser |
| Said line | Speaker's face | The line, windowed on the match | Time | Open note at that line | Play Clip · Copy Line · Change Speaker… |
| Setting | Glyph | Name | Current value | Turn On / Turn Off, palette stays open | Open in Settings |
| Command | Glyph | Verb | Its shortcut | Run | — |
| Space, folder | Glyph | Name | — | Open | — |
| Contact who isn't a person yet | Outlined circle, one letter | Name | Contact | Name | — |

- Faces are one letter in the person's hue. Notes show their people everywhere, as in the rest of the app: up to three faces, as on Home.
- A said line's text is cut around the match with a leading "…", so the matched word is never cut off.
- Said lines are grouped under their note's title and date.
- Settings that do nothing today (another app using the mic, battery below 20%, summarize with Codex, keep audio forever) are not indexed.
- The field's right end shows the verb only when Return does something other than Open ("Name ↩", "Merge ↩"), then a grey "⌘K" when the row has actions. Row data is never replaced.

## Empty state

The same on every page:

1. **Now**: the live conversation, only while there is one, always first.
2. **Not named yet**: up to three voices from the last day.
3. **Recent**: the five notes you opened most recently.

Actions for the page you are on are under View › Actions…, not here.

## Query: chips and parsing

- A parse is never applied silently. It shows as a row first: typing "arc" puts Archie Shou at the top, typing "last w" puts "Last week · Nov 2 – 8" there.
- **Tab** turns the highlighted row into a chip. **Return** on a person opens them; on a When row it commits.
- When two parses fit ("may", "sam", "mon"), both rows show, People first. ↓ then Tab takes the other. Text that is never tabbed is searched literally.
- Only the word being typed is considered for a chip.

**Who vs with**

- The default chip is "with Archie": conversations he was in, his own lines ranked first.
- Typing "said" after a person flips it to "Archie said". "i said" gives "I said". Backspace straight after undoes the flip and leaves the word as text.
- Keyboard route: ← onto the chip, then ↓ for its two meanings.

**Editing**

| Key | Does |
|---|---|
| Backspace at the start of the text | Selects the last chip; again deletes it |
| ← → | Step across chips, including one in the middle |
| Delete | Removes the selected chip |
| Typing | Returns to the text |
| Esc | Clears text, then chips, then leaves the step, then closes |

**When**

- Understood: today, yesterday, weekday names, this week, last week, month names, "nov 3".
- A weekday means the most recent one, today included.
- "Last week" is the previous calendar week, by the Mac's first weekday.
- The suggestion row shows the resolved dates before commit; the chip keeps the words.

**Chips with no words**

- "with Archie" + "Last week": those conversations, newest first.
- "Archie said" + "Last week": his longer lines, grouped by conversation.
- "with Archie" alone: Archie himself first, then his conversations.

**No results**

The list offers looser searches as rows, each with its count: "Anyone said · 3", "Without Last week · 1", "Heard as "dispersion" · 2". No explanatory text.

## Day boundary

- The day rolls at 6 am, and a conversation belongs to the day it started.
- Measured: 62 of 284 conversations start between midnight and 4 am; 349 lines fall in the 4 am hour and ten in the 5 am hour.
- Home's day headings, "today" totals and the chips all use the same function.

## Matching and ranking

**Two tiers**

| Tier | What | When it answers |
|---|---|---|
| Instant | People, voices, note titles, settings, commands, spaces | In the same event as the keystroke, on the main thread |
| Slow | Note bodies and said lines (the existing full-text index) | 0.5–14 ms later, off the main thread |

- Only the instant tier can be the top hit.
- Slow results land below and never move the selection.
- The top hit changes only on a keystroke. Once you arrow, the selection is pinned to that row.
- **Return before results:** what Return does depends only on the keys typed. On a slow-tier row from an older query, Return waits for the current query's results.

**Order**

One top hit across kinds, then fixed sections: People, Notes, Said, Heard as, Settings, Commands, Spaces. Sections never reorder.

**Names** match by word prefix, initials ("jz") and aliases. A matched alias shows in brackets.

**Typos:** when a word finds nothing, fall back to indexed words one edit away (two for eight letters or more).

**Speech-recognition spellings ("Heard as")**

- Double Metaphone on its own is unusable: "jeffrey" shares a code with "every" (180 uses) and "archie" with "work" (374).
- Gate: same first letter and Jaro-Winkler ≥ 0.82.
- Frequency cap: drop variants used more than 10 times in the transcripts.
- Applied only to query words that are a known name or a learned word.
- Survivors go in a "Heard as" section that can never be the top hit.
- Known leftovers: victor→vector, liam→lime. Multi-word mishearings ("air term") are only caught by the learned-words list.

**Learning:** only as a tie-break among names, keyed to what was typed.

**Notes and lines in the slow tier**

- Notes come in three tiers: every word in the title, every word in the title, people or summary, then the rest (words only in the text).
- Within a tier, and among said lines, bm25 is multiplied by freshness: 1 today, ½ at two weeks, ¼ at six weeks.
- bm25 alone sorted passing mentions by note length, so a short note from a month ago beat yesterday's.
- Freshness for lines is worked out in the query from each row ID, which holds the seconds before 2242 above the line's index. FTS5 meets the newest lines first, so the search costs what bm25 alone did.

## Audio

| Where | Key |
|---|---|
| Any list outside the palette | Space plays the highlighted row |
| Palette, field empty | Space plays |
| Palette, anywhere | ⌘Y plays; again stops |
| Inside a clip | ⌥⌘← and ⌥⌘→ move 3 s |

- **Audition** is a remembered toggle, off by default. When on, moving the selection plays that row from its start after a 120 ms pause and stops the previous clip.
- Playback continues while the playing row stays selected. It stops when that row leaves the list or the palette closes.
- Samples are capped at 15 s.

## Actions (⌘K again)

⌘K opens the palette, and pressed again opens the selected row's actions; Esc is the only way out. It used to be ⌘J, with ⌘K closing the palette: two keys to learn where one does both. The actions step: the field shows the row as a chip, the list becomes its actions, the preview stays on that row. Typing filters. Esc or Backspace on an empty field goes back to the results with the same row selected.

Where each action leaves you:

| Action | After |
|---|---|
| Play Voice, Play Clip | Stays in the step; the row shows it is playing; again stops |
| Rename… | Opens the name step; on Return, back on the results, same row, undo line |
| Merge Into… | Opens the merge step; on Return, back on the results, next row selected, undo line |
| Mark as Me | Back on the results, same row, undo line |
| Discard Voice | Back on the results, next row selected, undo line |
| Change Speaker… | Opens a person step; on Return, back on the results, same row, undo line |
| Copy as Markdown, Copy Link, Copy Line | Back on the results, same row, one line "Copied" |
| Export…, Open in Browser, Open, Open in Settings | Closes the palette |

Action shortcuts (⇧⌘L, ⌘⌫, ⌘Y) also work straight from a row. Right-click on any row opens the same list.

## Naming voices

"Not named yet" is an inbox. Return on a voice, or Name Voices, opens the naming step at that voice.

- The field is the name field. Arriving at a voice plays it; audition is always on here.
- The list has three parts:
  - **Merge into**: people already named, each with a closeness bar. Return merges.
  - **Name as**: contacts who aren't people yet, then the typed text as a new name. Return names.
  - **Skip ⇥** and **Discard Voice ⌘⌫** as the last two rows, which is how those keys are taught.
- A contact who is already a person appears only under Merge into.
- With an empty field the list shows people who sound alike and names said in that voice's conversations. Nothing is preselected unless the voice match is strong, so Return can't name by accident.
- The field's right end shows "2 of 5" and the verb, "Merge ↩" or "Name ↩".

| Key | Does |
|---|---|
| Typing | Filters; a space is typed |
| ↑ ↓ | Move through the list |
| Return | Names or merges |
| Tab, ⇧Tab | Skip, back |
| ⌘⌫ (empty field) | Discard as noise |
| Space (empty field), ⌘Y | Replay |

After each decision the undo line shows, the step advances and plays the next voice. After the last one it returns to the palette with no message.

Five voices take about 14 keys: ⌘K ↓ Return, two named from contacts (4 each), one merged from a strong suggestion (1), one discarded (1), one skipped (1).

## Merge

- The step lists **Sounds alike** (voice distance under 0.6, closest first, with a closeness bar) and then **Everyone** alphabetically.
- The preview shows both voices, each with a sample, and where both were heard.
- Arriving on a candidate plays it. ⌘Y flips between the voice being merged and the candidate, each from its start. Space does the same while the field is empty.
- Measured: Speaker 46's nearest named person is Archie at 0.51, then Jeffrey at 0.61. For Speakers 37–45 the nearest is 0.64–0.85 away, so they have no "Sounds alike" rows.

## Undo

Nothing is undoable today, and a merge wipes the merged voice's signature.

- **Mechanism:** real ⌘Z, app-wide, no time limit. The Edit menu names it: Undo Merge, Undo Rename, Undo Discard, Undo Name.
- **Confirmation:** only Forget, which can't be undone.

What a merge triggers, and what ⌘Z has to do:

| Effect | Today | ⌘Z |
|---|---|---|
| Voice signatures | The two are blended; the merged one is wiped | Restore both profiles from a snapshot |
| Lines | Unchanged; the old voice redirects to the new person | Remove the redirect |
| Notes | No rewrite: 245 of 267 note bodies name people by handle | Nothing to do |
| Titles | 20 have a name written out and go stale | Nothing; they were not changed |
| Shared notes | Re-sent on the next sync, every two minutes | Held for 10 s; after that, sent again with the old names |
| Lines heard in between | Labelled with the merged person | Stay with them |

A rename does the same without the voice changes. A discard only hides the voice and was already reversible.

**The undo line**

- One line, "Merged Speaker 46 into Archie Shou" with "Undo ⌘Z" at its right.
- It floats over the bottom of the list and pushes nothing. The list keeps a matching inset so its last row is never hidden.
- It stays 10 seconds, the same as the hold-off, or until another action replaces it.
- If the palette closes first, the same line sits in the sidebar's status row for the rest of the 10 seconds. The sidebar is narrow, so there the line may take two rows and shows "⌘Z" without the word Undo.

## Keys

| Key | Does |
|---|---|
| ⌘K | Open the palette; again, the highlighted row's actions |
| ⌘F | Filter the page you are on |
| ↑ ↓, ⌃N ⌃P | Move |
| ⌘↑ ⌘↓ | Jump between sections |
| Return | The row's main action |
| ⌘Return | Open without closing the palette |
| Space | Play, outside a field or while the field is empty |
| ⌘Y | Play; in the merge step, flip between the two voices |
| ⌥⌘← ⌥⌘→ | Skip 3 s inside a clip |
| Tab | Turn the highlighted row into a chip; in naming, skip |
| ⇧⌘L | Merge Into… |
| ⌘⌫ | Discard Voice, while the field is empty |
| ⌘L | Go to Current Conversation |
| ⌘Z, ⇧⌘Z | Undo, redo |
| ⌘1–9 | Run that row |
| Esc | Clear text, then chips, then leave the step, then close |
| Backspace on an empty field | Select the last chip, or leave the step |

Why these:

| Shortcut | Reason |
|---|---|
| ⌘K | Means Add Link in rich text; Hobola has none, and the app already uses it |
| ⌘Y | Finder's Quick Look key; this is the audio preview |
| ⇧⌘L | The Contacts key for merging cards |
| ⌘⌫ | Finder's Move to Trash; a discarded voice can be restored |
| ⌥⌘← → | Music's seek keys |
| ⌘L | Music's Go to Current Song |
| Rename | No shortcut. ⌘R means Reply and Reload, and no Apple app renames with it |

## Menu bar

The menu bar exists only while the main window is open. Every action with a shortcut is in it, so Help-menu search finds it.

| Menu | Items |
|---|---|
| Edit | Undo ⌘Z · Redo ⇧⌘Z · Search… ⌘K · Find ⌘F |
| View | Home · People · My Notes · Actions… (for the page; no key) |
| Person | Name… / Rename… · Merge Into… ⇧⌘L · Mark as Me · Discard Voice ⌘⌫ · Name Voices… |
| Note | Copy as Markdown ⇧⌘C · Copy Link · Export… ⇧⌘E · Copy Line · Change Speaker… |
| Controls | Play ⌘Y · Skip Back ⌥⌘← · Skip Forward ⌥⌘→ · Audition While Browsing · Go to Current Conversation ⌘L · Pause Listening · Forget the Last… |

Items that don't apply are disabled, not hidden.

## Opening it

- **Popover:** ⌘K in the menu bar popover opens the main window with the palette. The popover is 410 wide and can't hold two panes.
- **System-wide:** none. There is no global shortcut, and none is planned.
- **The dead Settings row:** General shows "Open Ebola ⌃⌥H", but nothing registers that shortcut and nothing ever will. The row is removed in phase 2.

## Sidebar and the search page

- The sidebar's search field becomes a quiet "Search ⌘K" row above Home. It doesn't change while the palette is open.
- The search results page is deleted. The palette's list scrolls through every hit, and the preview shows more context than the page did.
- Back from an opened result returns to the previous page. Reopening ⌘K within 30 seconds restores the query, selected so typing replaces it.

## Strings

Everything the palette and its actions can show.

- **Placeholders:** Search · Name · Person · Action
- **Sections:** Now · Not named yet · Recent · People · Notes · Said · Heard as · Settings · Commands · Spaces · Merge into · Name as · Sounds alike · Everyone · No results
- **Preview labels:** Latest notes · Recent lines · Also said · Heard in · Both heard in
- **Chips:** with Archie · Archie said · I said · Today · Yesterday · Tuesday · This week · Last week · November
- **Steps:** Name Speaker 46 · Rename Jeffrey Zang · Merge Speaker 46 into · Forget the last · the row's own name for its actions
- **Field verbs:** Name ↩ · Merge ↩ · Turn On ↩ · Turn Off ↩ · Search ↩
- **Row data words:** Contact · New · Now
- **Actions:** Play Voice · Play Clip · Name… · Rename… · Merge Into… · Mark as Me · Discard Voice · Restore Voice · Open · Open in Note · Copy Line · Change Speaker… · Copy as Markdown · Copy Link · Export… · Open in Browser · Open in Settings · Skip
- **Commands:** Pause Listening · Resume Listening · Forget the Last… · Name Voices · Go to Current Conversation · Check for Updates…
- **No-results rows:** Anyone said · Without Last week · Heard as "…"
- **Undo line:** Named Archie Shou · Renamed to Archie Shou · Merged Speaker 46 into Archie Shou · Discarded Speaker 46 · Marked as you · Copied, each followed by "Undo ⌘Z" except Copied
- **Counter:** 2 of 5

"Not named yet" is kept because the People page already says it. "Unnamed" reads as a permanent state, and "New voices" is false for old ones.

## Data work

| Need | Exists | New |
|---|---|---|
| Recent | Nothing records opens | A short log of opened notes (id and time, last 50), written when a note is opened |
| Full-text search | `SearchEngine`: two in-memory indexes, stemming, prefix on the last word, learned mishearings | Snippets windowed on the match for one-line rows |
| Instant tier | People are matched on the main thread by name prefix | Note titles, settings, commands, spaces; initials and aliases |
| Heard as | The learned-words list | A phonetic code per distinct word, built with the index off the main thread; the gate and the cap |
| Typos | None | Edit-distance fallback over the distinct words (3 ms measured for 11,653 words) |
| Voice distance | Signatures and cosine distance inside `SpeakerRegistry` | A call that returns named people by distance from a voice |
| Name suggestions | Contacts by typed prefix | Names said in the conversations a voice spoke in (said in about a third of them) |
| Voice samples | `Library.samples`, the person's quote | Nothing |
| Undo | Restore for a discarded voice | Profile snapshots in the registry, registered with the window's undo manager |
| Hold-off | A two-minute sync loop | A 10 s gate on it after a merge, rename or discard |
| Chips | None | A pure parser: text and today's date in, chips and remaining words out |
| Day boundary | Calendar midnight in four places | One shared function, 6 am |
| List selection | Arrow keys only in the search field and the name suggestions | A shared selection model: highlighted row, keys, and the highlighted row published to the menu bar |

Not available: calendar events (the app has no calendar access) and call participants (a call record holds only the app's name).

## Performance budgets

| What | Budget | Measured so far |
|---|---|---|
| ⌘K to first frame, warm | 16 ms on the main thread | 16–20 ms median with a stand-in panel, 21–36 ms worst |
| ⌘K to first frame, first time | 50 ms | 60–111 ms with a stand-in panel |
| Instant tier, per keystroke | 4 ms | Not built |
| Slow tier, two letters or more | 16 ms | 0.5–4 ms |
| Slow tier, one letter | 33 ms | 4–14 ms |
| Preview after the selection moves | 16 ms | Not built |
| Audition, selection to sound | 120 ms pause, then 50 ms | Not built |

How they are held:

- Build the panel hidden when the window is made, so the first open is a warm one.
- Keep the collected search data cached and refresh it when the library changes, not on open (2.5–7 ms today).
- Start the 80 ms index build on open, off the main thread.
- No animation.

**The benchmark:** a debug switch, `HOBOLA_BENCH=palette`, run offline against a copy of real data. It opens the palette twelve times, types a fixed list of queries, moves the selection, prints medians and worst cases, and exits non-zero when any budget is missed. It is run before a phase is called done. Debug builds never read the keychain (see `AGENTS.md`).

## Phases

Each one ships on its own.

| Phase | Builds | You can use | Deleted |
|---|---|---|---|
| 1. People | The list model on the People page; ⌘Z with snapshots and the hold-off; the panel with the naming and merge steps; audition; the Person, Controls and Edit menus | Arrow through voices and hear each; name, merge, discard and undo from the keyboard; Name Voices | The Name… popover on People cards |
| 2. ⌘K | The palette's empty state and Recent log; both tiers; the preview pane; the ⌘J step; the Return rule; ⌘K from the popover; the benchmark | Search everything, act on any row, jump to the live note | The sidebar field, the search results page, and the "Open Ebola ⌃⌥H" row in Settings |
| 3. Chips | The who/when parser, "said", chips-only results, no-results rows, the 6 am day on Home and in the palette | "what did Archie say about pricing last week" | The midnight day logic |
| 4. Spellings | Heard as, the typo fallback, the learning tie-break | Finding names the transcriber misspelled | — |
| 5. Every list | The list model and ⌘F on Home, My Notes and a note's transcript; the Note menu | The same keys on every page | — |

## Phase 1, as built

Built as specified, with these additions found while using it:

- Renaming someone who already has a name, from Person › Rename…, is the naming step with a "Rename …" chip and no Skip or Discard rows. The Rename button on a person's page keeps the old editor, because that is also where an account is linked and "This is me" is unset.
- Person › Mark as Me reads "Not Me" for the owner and unsets it.
- ⇧Tab in naming passes over voices already named, merged or discarded in that sweep.
- Undo puts back only what the change altered. An account linked afterwards, or speech heard afterwards by someone whose talk time the change didn't touch, stays.
- A new name typed all in lower case gets its capitals.
- ⌘Z in the panel undoes the last change to a voice while its field is empty. With text in the field, and in every other field, it undoes typing.
- On the People page the cards are two across, so ← → move along a row of cards and ↑ ↓ move between rows.
- Debug builds: `HOBOLA_MENUS=1` gives the test window its menu bar, and an offline run with a data copy can name, merge and discard.
- With Audition While Browsing on, the voice the highlight leaves stops at once, including when the next one has nothing to play.
- In the merge step, a candidate's clip stops when typing takes that candidate out of the list.
- Every pull request that touches the app is built for release and tested on the release runner (`.github/workflows/check-app.yml`).

Walkthroughs, by key presses only, on a debug build with a copy of real data. Phase 1 has no ⌘K yet, so both start on the People page:

| Walkthrough | Expected with ⌘K | Actual in phase 1 | Keys |
|---|---|---|---|
| Name a voice not named yet | 8 | 8 | ↓ → Space Return a r l Return |
| Merge Speaker 44 into Jeffrey | 7 | 8 | ↓ ↓ ↓ → ⇧⌘L j e Return |

The merge takes one more key because, without ⌘K, Speaker 44 is reached with four arrow keys where typing "44" would take two after ⌘K.

Screens from that run are in `command-palette/phase-1/`.

## Phase 2, as built

Built as specified, with these differences:

- **Change Speaker…** shows "Changed to Archie Shou" with no Undo. Giving a line to someone else isn't one of the undoable changes yet.
- **Copy Link** copies a link for the note's space when it is in one, and otherwise for anyone signed in at proletic.co. It never makes a public link; those stay in the Share menu.
- **Names** match by word start and initials. Aliases aren't matched: people have none yet.
- **Forget the Last…** opens a step with nothing preselected, which is its confirmation.
- **Settings** lists the five switches that work (Launch at login, Live transcript in menu bar, Record calls, Stop listening when locked, Let agents read notes) and the six pages of Settings. Return on a page opens it.
- **Spaces** lists My notes, each space and each folder.
- **Recent** shows the latest notes until five have been opened.
- A said heading shows how many more lines its note has ("3 more").
- ⌘Z in the palette's field undoes the last change to a voice while that change's undo line is showing, even with a search typed.
- The actions chip is the row's name without its face.
- Debug builds: `HOBOLA_PALETTE=<words>` opens ⌘K with them typed, `HOBOLA_NOW` sets the time "Not named yet" counts back from, `HOBOLA_DARK=1` forces dark, and `HOBOLA_KEYS=<file>` plays key presses from a file through the app's own event queue.

Walkthroughs, on a debug build with a copy of real data. The keys were played through the app's own event queue (`HOBOLA_KEYS`), not by an outside tool, and the menu bar's shortcuts (⇧⌘L, ⌘Z) ran their menu actions directly, because a background app's menu items stay disabled:

| Walkthrough | Expected | Actual | Keys |
|---|---|---|---|
| Jump to the note being written | 2 | 2 | ⌘K Return |
| Turn a working setting on | 8 | 8 | ⌘K r e c o r d Return |
| Name a voice not named yet, something live | 8 | 7 | ⌘K ↓ Return a r l Return (8 with the fourth letter typed) |
| Name a voice not named yet, nothing live | 8 | 6 | ⌘K Return a r l Return |
| Merge Speaker 44 into Jeffrey | 7 | 7 | ⌘K 4 4 ⇧⌘L j e Return |

After the naming and the merge, ⌘Z put every profile back exactly. All four were run again on the last commit before merging, with the same counts.

The benchmark, three runs, medians (worst):

| What | Budget | Measured |
|---|---|---|
| ⌘K to first frame, warm | 16 ms | 18–23 ms (31 ms): over |
| ⌘K to first frame, first time | 50 ms | 66–123 ms: over |
| Instant tier, per keystroke | 4 ms | 0.1 ms (0.8 ms) |
| Slow tier, one letter | 33 ms | 18–22 ms (30 ms) |
| Slow tier, two letters or more | 16 ms | 6–7 ms (39 ms) |
| Preview after the selection moves | 16 ms | 9–12 ms (25 ms) |

The two open budgets are missed, in six runs out of six. The runs were on a busy machine and the window may have been behind others; what is left in the warm open is SwiftUI's own update and the move of focus to the field. Getting under 16 ms is still open work.

Screens from that run are in `command-palette/phase-2/`.

## Phase 3, people chips as built

The person half of phase 3. When chips, the 6 am day and no-results rows are still to come.

- **Tab** on a person or voice makes a "with" chip and takes the words that found them off the end of the text ("pricing arc" leaves "pricing"). The field's right end shows "Filter ⇥" while Tab would do that.
- **@, with:, from:** start picking a person, as in Discord: the list becomes People only, and Return or Tab makes the chip. "from:" makes "Archie said". A name with a space in it stays a pick while someone has it.
- "said" and a space typed straight after a chip flips it, and "i said" makes "I said". Backspace straight after undoes it, and "said" then stays a word until the field is emptied.
- A chip can be clicked to select it, and shows × on hover. Backspace on an empty field selects the last chip, then removes it. Esc clears the text, then the chips.
- With chips: notes they were all in, other people (to add another chip), and what was said in those notes, their own lines first. "… said" lists only their lines, no notes. Settings, commands and spaces are left out.
- In a query of more than one word, people matching the last word are offered under People too, for Tab, though the other words aren't in their name.
- With chips and no words: the people, then their notes newest first; with "… said", their lines of 40 characters or more, newest first.
- Workspace notes from other Macs know people only by name, so a chip matches them by full name.
- Chips come back with the text when ⌘K is reopened within 30 seconds.

With it, two fixes to what phase 2 built:

- Every keystroke and chip scrolls the list to its top. The top it scrolled to was a view with no height, which SwiftUI never scrolled to, so after arrowing down a new letter left the list scrolled with its selected first row out of sight.
- The preview marks what was found: in a note's title, people and text, and in the lines around a said line. The words FTS5 matched are marked whole, so a stem ("priced" for "pricing") or a learned spelling is marked too, and typed words mark the start of words they begin. When the match is further down a note, the preview starts a line above it, or shows the thread's earlier note that has it; a note not written yet shows its matching lines.

## Tests

Unit tests:

- **Chip parser:** person and when suggestions, two parses fitting, "said" and its Backspace, weekday and last-week resolution on fixed dates, text that must stay literal.
- **Day boundary:** 5:59 am and 6:00 am, a conversation that crosses 6 am, daylight-saving days.
- **Ranking tiers:** only the instant tier is the top hit; sections keep their order; slow results append below.
- **Return before results:** Return on a stale slow-tier row waits; Return on an instant row acts at once; the selection is pinned after arrowing.
- **Phonetic gate:** the real hits (moulik→mulk, granola→grenola), the rejected ones (jeffrey→every, shou→show), the frequency cap.
- **Undo:** a merge then undo restores both profiles exactly; the hold-off blocks a sync inside 10 s.
- **Snippets:** the match is inside a one-line row for an early, middle and late match.

In the real app, before a phase is called done, on a debug build against a copy of real data, driven by key presses only and counted:

| Walkthrough | Keys expected | Phase |
|---|---|---|
| Name the stranger from yesterday's call | 8 | 1 |
| Merge Speaker 44 into Jeffrey | 7 | 1 |
| Jump to the note being written | 2 | 2 |
| Turn a working setting on | 8 | 2 |
| What Archie said about pricing last week, and hear it | 20 | 3 |

Each is recorded with its actual count in the phase's pull request, next to the benchmark output.

## Open questions

None. The last two were settled: the mark column is three faces wide, and there is no system-wide shortcut.

## Screens

| | |
|---|---|
| Empty, while recording | ![](command-palette/1-empty-recording.png) |
| Chips, said lines, preview | ![](command-palette/2-chips-said-lines.png) |
| ⌘J step, light, over a note | ![](command-palette/3-actions-step-light.png) |
| Merge step | ![](command-palette/4-merge.png) |
| Naming, mid-flow | ![](command-palette/5-naming.png) |
| Undo line | ![](command-palette/6-undo-line.png) |
| No results | ![](command-palette/7-no-results.png) |
