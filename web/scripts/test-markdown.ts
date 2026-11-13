// Checks that Copy as Markdown writes a note the way the Mac's
// `NoteDocument` does. `TZ=UTC bun scripts/test-markdown.ts`
import { noteMarkdown } from "~/app/_components/markdown";
import type { Person } from "~/server/library";

import { check, finish } from "./harness";

const person = (handle: string, name: string, isOwner = false): Person => ({
  noteId: "n",
  handle,
  name,
  fullName: name,
  label: name,
  isOwner,
  memberId: null,
  memberImage: null,
  linkedBy: null,
});

const line = (
  speaker: string | null,
  start: string,
  text: string,
  aside = false,
) => ({ speaker, start, text, aside });

const note = {
  title: "Weekly sync",
  body: "\n## Decisions\n\n- @S2 owns the budget, @S10 reviews it, @S9 left early\n",
  startedAt: new Date("2026-10-12T14:05:00Z"),
  durationSeconds: 44 * 60,
  people: [
    person("S1", "Moulik", true),
    person("S2", "Jeffrey"),
    person("S10", "Priya"),
    person("U-00af", "Unknown"),
  ],
  transcript: [
    {
      start: "2026-10-12T14:05:00Z",
      end: "2026-10-12T14:23:00Z",
      lines: [
        line("S2", "2026-10-12T14:05:00Z", "The budget is open."),
        line("S2", "2026-10-12T14:05:09Z", "Hang on.", true),
        line(null, "2026-10-12T14:06:00Z", "Is this the room?"),
        line("S1", "2026-10-12T14:07:00Z", "It is."),
      ],
    },
    {
      start: "2026-10-12T15:00:00Z",
      end: "2026-10-12T15:00:20Z",
      lines: [line("S10", "2026-10-12T15:00:00Z", "One more thing.")],
    },
  ],
};

const time = (iso: string) =>
  new Date(iso).toLocaleTimeString(undefined, {
    hour: "numeric",
    minute: "2-digit",
  });
const day = new Date(note.startedAt).toLocaleDateString(undefined, {
  weekday: "short",
  day: "numeric",
  month: "short",
  year: "numeric",
});

const site = "https://notes.example";

const without = noteMarkdown(note, false, site);
check(
  "Title, then when, how long and who, the owner last, then the body with names",
  without ===
    `# Weekly sync\n\n${day}, ${time("2026-10-12T14:05:00Z")} · 44m · Jeffrey, Priya, Moulik\n\n` +
      "## Decisions\n\n- Jeffrey owns the budget, Priya reviews it, someone left early\n",
  without,
);
const withTranscript = noteMarkdown(note, true, site);
check(
  "The transcript follows when asked for: a heading per conversation, runs by speaker, asides in italics",
  withTranscript ===
    without +
      "\n## Transcript\n\n" +
      `### ${day}, ${time("2026-10-12T14:05:00Z")} · 18 min\n\n` +
      `**Jeffrey** · ${time("2026-10-12T14:05:00Z")}\nThe budget is open. *Hang on.*\n\n` +
      `**Unknown** · ${time("2026-10-12T14:06:00Z")}\nIs this the room?\n\n` +
      `**Moulik** · ${time("2026-10-12T14:07:00Z")}\nIt is.\n\n` +
      `### ${day}, ${time("2026-10-12T15:00:00Z")} · 1 min\n\n` +
      `**Priya** · ${time("2026-10-12T15:00:00Z")}\nOne more thing.\n`,
  withTranscript,
);
check(
  "No transcript section when the viewer wasn't given one",
  noteMarkdown({ ...note, transcript: [] }, true, site) === without,
);
const days = noteMarkdown(
  {
    ...note,
    transcript: [
      note.transcript[0]!,
      { ...note.transcript[1]!, start: "2026-10-14T15:00:00Z" },
    ],
  },
  false,
  site,
);
check(
  "A note over several days says from when to when",
  days.split("\n")[2]!.includes(" – ") &&
    days.split("\n")[2]!.endsWith("· 44m · Jeffrey, Priya, Moulik"),
  days.split("\n")[2],
);
const linked = noteMarkdown(
  {
    ...note,
    body: "Follows [Kickoff](/notes/abc-123). See [the doc](https://example.com/notes/x).",
  },
  false,
  site,
);
check(
  "A link to another note is a full address, and other links are left alone",
  linked.endsWith(
    "Follows [Kickoff](https://notes.example/notes/abc-123). See [the doc](https://example.com/notes/x).\n",
  ),
  linked,
);

finish();
