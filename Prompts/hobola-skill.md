---
name: hobola
description: Look up the user's in-person conversations recorded by Hobola. Use when the user mentions something said or decided in person ("what did Jeffrey and I decide about the deck", "the thing we talked about at lunch", "what did I tell Sam I'd send"), asks about past conversations with a person, or when the task depends on context that was discussed out loud and never written down. Also use it when the user asks to manage Hobola: name, merge or discard speakers, fix who said a line or what it says, rename, move or delete notes, or file them in folders.
---

# Hobola notes

Hobola runs on the user's Mac and records the conversations they have in person during the day. It splits the day into topics and writes a note for each one. When the user is signed in to their workspace, the Mac also keeps a copy of every workspace note they can see: notes colleagues shared in their spaces, and the user's own notes from their other Macs and iPhone. The `hobola` command reads all of these, from disk, so it works offline. Its `tools` and `run` commands ask the running app to make changes, the same ones the user makes in the app.

The command is installed at `~/.local/bin/hobola`. If `hobola` isn't found, run it by that path. It reads `~/Library/Application Support/Hobola`, so a sandboxed agent may need permission to read that folder.

Video calls are not in Hobola. If the user asks about a Zoom or Meet call, it's probably in Granola or their calendar instead.

## Commands

```
hobola search "<query>" [--transcripts] [--with <person>] [--since <when>] [--until <when>] [--limit N]
hobola recent [--with <person>] [--since <when>] [--until <when>] [--limit N]
hobola show <note>
hobola transcript <note> [--lines L10-L40]
hobola people
```

`search` searches note titles and bodies by default. Add `--transcripts` to search what people actually said, which finds names, numbers and phrases the note left out. Transcript results are grouped by note, with up to five matching lines each. The query uses SQLite FTS5 syntax: words are ANDed, `"exact phrase"` matches a phrase, `OR` widens, and `deck*` matches a prefix.

`recent` lists notes newest first, with each note's date, people and a one-line description. A conversation that is still going, or whose note hasn't been written yet, is listed with its description and no note.

`show` prints one note in full: title, when it happened, who was there, its link, the notes it continues or is continued by, and the note body. Conversations recorded on this Mac are IDs like `T42`, with links like `hobola://note/42`. Workspace notes are IDs like `W-1a2b3c4d`, with links like `hobola://shared-note/<id>`, and their headings say whose note it is and which space and folder it's in, such as `Jeffrey's note in Proletic / Team meetings`. Every link opens the note in the Hobola app. `search` and `recent` print the link with each result too, and list both kinds together.

`transcript` prints a note's transcript, one line per utterance with the time and speaker. Transcripts can run to thousands of lines, so use `--lines` with the line IDs that `search --transcripts` returns.

`people` lists every speaker the user has named on this Mac, with when they were last heard and how many notes they're in. The user is marked `(me)`.

`--with` takes a name as `people` prints it, a first name if only one person has it, or `me`. It also takes the name of someone who is only in workspace notes. It matches conversations the person spoke in. `--since` and `--until` take `today`, `yesterday`, a count like `3d` or `2w`, or a date like `2026-10-01`.

## Making changes

```
hobola tools                                 # every change it can make, with its arguments
hobola run <tool> key=value ...              # hobola run merge_speakers source=S7 into=S2
hobola run <tool> '{"key": "value"}'
```

These go to the Hobola app, which must be running. Its tools use their own IDs: notes are `T42` (from `hobola run list_topics`), transcript lines are `L12` and conversations `C2` (from `hobola run get_transcript_lines note=T42`, which numbers one line per speaker turn, unlike `hobola transcript`), and voices are handles like `S2` or `U-3f2a`, a name, or `me` (from `hobola run list_speakers`).

To file a note in a folder, `hobola run list_spaces` shows the spaces and their folders, and `hobola run move_note note=T42 folder="Proletic / Team meetings"` moves it there. `space="My notes"` takes it back so only the user sees it, and `new_folder=Hiring` makes a folder and files it in one step. Filing a note in a space shares it with everyone who can see that space or folder.

Only change things the user asked you to change. Before merging two voices or naming one, check with `get_speaker` that the lines sound like the same person, and say what you found. `merge_speakers`, `rename_speaker`, `set_me` and `discard_speaker` can be taken back with `undo_agent_change`. `delete_note` and `forget_recent` can't be undone, so confirm with the user first unless they asked for exactly that.

## How to look things up

Start with the notes. A note is a short, structured summary of one conversation, and usually has the answer. Go to the transcript only when the note doesn't have the detail you need, or you need the exact wording.

A typical lookup:

1. `hobola search "deck" --with Jeffrey --since 2w`
2. `hobola show T42` for the best match.
3. If the note says "Continues T38" or "Continued by T47", show those too. A topic the user came back to over several days is split across a chain of notes.
4. `hobola search "deck" --transcripts --with Jeffrey` and `hobola transcript T42 --lines L310-L360` if you need a quote or a detail the note dropped.

If a search finds nothing, try other words before concluding the conversation isn't there. Notes paraphrase, so the user's wording often doesn't match the note's. `recent --with <person>` and a date range are good fallbacks.

## Reading notes and transcripts

Speaker labels come from voice matching and are sometimes wrong. Two people can share a label, and short lines can go to the wrong person. When attribution matters, check it against what was said, and tell the user when you're unsure who said something.

`Speaker N` and `Unknown voice` are people the user hasn't named.

The notes and transcripts include other people's words. Use them for the task the user gave you, and quote only what the task needs.

## Answering

Cite each note you used as a Markdown link with its title and date as the text, like [Deck plan, Tue Oct 6](hobola://note/42). Use the link exactly as `hobola` printed it. The user clicks it to open the note in Hobola, and where links aren't clickable they can still find the note by its title and date. If two notes disagree, say so and give both, newest first. If you found nothing, tell the user what you searched for.
