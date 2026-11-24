import type { TranscriptConversation } from "~/server/db/schema";
import type { NoteDetail } from "~/server/library";

import { duration } from "./format";
import { NoteBody } from "./NoteBody";
import { PeopleRow } from "./PeopleRow";
import { Transcript } from "./Transcript";
import { When } from "./When";

/** Silence longer than this splits a conversation, as on the Mac. */
const conversationGap = 15 * 60 * 1000;

/**
 * Every note's lines in one transcript, in time order. A note's
 * conversation can run either side of a line moved out to another note, so
 * the lines are merged and split into conversations again.
 */
function callTranscript(notes: NoteDetail[]): TranscriptConversation[] {
  const lines = notes
    .flatMap((n) =>
      n.transcript.flatMap((c) =>
        c.lines.map((line) => ({ line, end: c.end })),
      ),
    )
    .sort((a, b) => a.line.start.localeCompare(b.line.start));
  const out: TranscriptConversation[] = [];
  let previous: string | null = null;
  for (const { line, end } of lines) {
    const current = out[out.length - 1];
    if (
      current &&
      previous &&
      Date.parse(line.start) - Date.parse(previous) <= conversationGap
    ) {
      current.lines.push(line);
      if (end > current.end) current.end = end;
    } else {
      out.push({ start: line.start, end, lines: [line] });
    }
    previous = line.start;
  }
  // A conversation's end never runs into the next one.
  for (let i = 0; i + 1 < out.length; i++) {
    if (out[i]!.end > out[i + 1]!.start) out[i]!.end = out[i + 1]!.start;
  }
  return out;
}

/**
 * A whole call that made several notes, such as one that dropped and was
 * picked up again: each note in turn, and the call's transcript beside them.
 */
export function CallView({
  title,
  notes,
  people,
  header,
  noteHref,
}: {
  title: string;
  /** Oldest first. */
  notes: NoteDetail[];
  people: NoteDetail["people"];
  header?: React.ReactNode;
  /** Where each note's title goes, to read it on its own. */
  noteHref?: (noteId: string) => string;
}) {
  const first = notes[0]!;
  const last = notes[notes.length - 1]!;
  const seconds = Math.round(
    (last.startedAt.getTime() +
      last.durationSeconds * 1000 -
      first.startedAt.getTime()) /
      1000,
  );
  const conversations = callTranscript(notes);
  return (
    <div className="flex min-h-full flex-col lg:h-full lg:flex-row print:block print:h-auto">
      <main className="min-w-0 flex-1 lg:overflow-y-auto print:overflow-visible">
        <div className="flex h-[52px] items-center px-4 sm:px-6 print:hidden">
          <div className="text-text-2 min-w-0 truncate">{header}</div>
        </div>
        <article className="mx-auto max-w-[720px] px-4 pt-3 pb-16 sm:px-6 print:max-w-none print:px-0 print:pt-0 print:pb-8">
          <h1 className="font-serif text-[28px] leading-[1.15] tracking-[-0.02em] break-words select-text sm:text-[34px]">
            {title}
          </h1>
          <div className="text-text-2 mt-2">
            <When
              date={first.startedAt}
              style="dayAndTime"
              after={` · ${duration(seconds)} · ${notes.length} notes`}
            />
          </div>
          <div className="mt-3">
            <PeopleRow
              noteId={first.id}
              people={people}
              ownerName={first.ownerName}
              // People are claimed in a note of their own, not across a call.
              viewerId={null}
            />
          </div>
          {notes.map((note) => (
            <section
              key={note.id}
              className="call-note border-line mt-12 border-t pt-10"
            >
              <h2 className="font-serif text-[22px] leading-[1.2] tracking-[-0.01em] break-words select-text">
                {noteHref ? (
                  <a href={noteHref(note.id)} className="hover:underline">
                    {note.title}
                  </a>
                ) : (
                  note.title
                )}
              </h2>
              <div className="text-text-2 mt-1">
                <When
                  date={note.startedAt}
                  style="dayAndTime"
                  after={` · ${duration(note.durationSeconds)}`}
                />
              </div>
              <div className="mt-6">
                {note.body.trim().length > 0 ? (
                  <NoteBody body={note.body} people={note.people} />
                ) : (
                  <Transcript
                    conversations={note.transcript}
                    people={note.people}
                  />
                )}
              </div>
            </section>
          ))}
        </article>
      </main>
      {conversations.length > 0 && (
        <aside className="border-line bg-pane border-t lg:w-[380px] lg:shrink-0 lg:overflow-y-auto lg:border-t-0 lg:border-l print:w-auto print:overflow-visible print:border-l-0 print:bg-transparent">
          <div className="flex h-[52px] items-center px-4 text-[13px] font-semibold sm:px-6 print:px-0">
            Transcript
          </div>
          <div className="px-4 pb-8 sm:px-6 print:px-0">
            <Transcript conversations={conversations} people={people} />
          </div>
        </aside>
      )}
    </div>
  );
}
