import type { TranscriptConversation } from "~/server/db/schema";
import type { NoteDetail, Person } from "~/server/library";

import { duration, minutes, time } from "./format";

// A note as Markdown for someone else to read, in the same form as the Mac's
// `NoteDocument`: names written out, dates in full, and the transcript if
// asked for.

/** A body with each `@S2` handle written out as the person's name. */
export function writeNames(body: string, people: Person[]) {
  // Whole handles in one pass, so @S1 never eats the start of @S10.
  return body.replace(
    /@(S\d+|U-[0-9a-f]{4})/g,
    (_match, handle: string) =>
      people.find((p) => p.handle === handle)?.name ?? "someone",
  );
}

/** "Mon 12 Oct 2026". */
function day(date: Date, year = true) {
  return date.toLocaleDateString(undefined, {
    weekday: "short",
    day: "numeric",
    month: "short",
    year: year ? "numeric" : undefined,
  });
}

const sameDay = (a: Date, b: Date) =>
  a.getFullYear() === b.getFullYear() &&
  a.getMonth() === b.getMonth() &&
  a.getDate() === b.getDate();

/** "Mon 12 Oct 2026, 2:05 PM · 44m · Jeffrey, Priya, Moulik". */
function meta(note: Note) {
  const start = new Date(note.startedAt);
  // When the last conversation in it started.
  const last = new Date(note.transcript.at(-1)?.start ?? note.startedAt);
  const span = sameDay(start, last)
    ? `${day(start)}, ${time(start)}`
    : `${day(start, start.getFullYear() !== last.getFullYear())} – ${day(last)}`;
  const names = note.people
    .filter((p) => p.isOwner || p.handle.startsWith("S"))
    .sort((a, b) => Number(a.isOwner) - Number(b.isOwner))
    .map((p) => p.name);
  return [span, duration(note.durationSeconds), names.join(", ")]
    .filter(Boolean)
    .join(" · ");
}

/** A heading with when it started, then each person's run of lines. Asides are in italics. */
function conversation(conversation: TranscriptConversation, people: Person[]) {
  const runs: TranscriptConversation["lines"][] = [];
  for (const line of conversation.lines) {
    const last = runs.at(-1);
    if (last?.[0]?.speaker === line.speaker) last.push(line);
    else runs.push([line]);
  }
  const start = new Date(conversation.start);
  const length =
    (new Date(conversation.end).getTime() - start.getTime()) / 1000;
  return [
    `### ${day(start)}, ${time(start)} · ${minutes(Math.max(length, 60))}`,
    ...runs.map((run) => {
      const name =
        people.find((p) => p.handle === run[0]!.speaker)?.name ?? "Unknown";
      const text = run
        .map((line) => (line.aside ? `*${line.text}*` : line.text))
        .join(" ");
      return `**${name}** · ${time(new Date(run[0]!.start))}\n${text}`;
    }),
  ].join("\n\n");
}

type Note = Pick<
  NoteDetail,
  "title" | "body" | "startedAt" | "durationSeconds" | "people" | "transcript"
>;

/** Links to other notes as full addresses, so they work wherever the text is pasted. */
export function absoluteNoteLinks(body: string, origin: string) {
  return body.replace(
    /\]\((\/notes\/[^)\s]+)\)/g,
    (_match, path: string) => `](${origin}${path})`,
  );
}

/**
 * Dates are in the reader's timezone, so this is made in the browser.
 * `origin` is the website's address, such as `https://notes.proletic.co`.
 */
export function noteMarkdown(
  note: Note,
  includesTranscript: boolean,
  origin: string,
) {
  const sections = [`# ${note.title}`, meta(note)];
  const body = absoluteNoteLinks(
    writeNames(note.body, note.people),
    origin,
  ).trim();
  if (body) sections.push(body);
  if (includesTranscript && note.transcript.length > 0) {
    sections.push("## Transcript");
    for (const each of note.transcript) {
      sections.push(conversation(each, note.people));
    }
  }
  return sections.join("\n\n") + "\n";
}
