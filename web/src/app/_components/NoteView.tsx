import type { NoteDetail } from "~/server/library";

import { duration } from "./format";
import { NoteBody } from "./NoteBody";
import { PeopleRow } from "./PeopleRow";
import { Transcript } from "./Transcript";
import { When } from "./When";

/** A note on the left and its transcript beside it, like the Mac app. */
export function NoteView({
  note,
  viewerId,
  viewerName,
  header,
  tools,
  focus,
}: {
  note: NoteDetail;
  viewerId: string | null;
  viewerName?: string;
  header?: React.ReactNode;
  tools?: React.ReactNode;
  /** When a line started, to mark it: the one a search result opened. */
  focus?: string | null;
}) {
  // Before the Mac has written the note, the transcript takes its place.
  const hasNote = note.body.trim().length > 0;
  const transcript = (
    <Transcript
      conversations={note.transcript}
      people={note.people}
      focus={focus}
    />
  );
  return (
    <div className="flex min-h-full flex-col lg:h-full lg:flex-row print:block print:h-auto">
      <main className="min-w-0 flex-1 lg:overflow-y-auto print:overflow-visible">
        <div className="flex h-[52px] items-center justify-between gap-3 px-4 sm:gap-4 sm:px-6 print:hidden">
          <div className="text-text-2 min-w-0 truncate">{header}</div>
          <div className="flex shrink-0 items-center gap-2">{tools}</div>
        </div>
        <article className="mx-auto max-w-[720px] px-4 pt-3 pb-16 sm:px-6 print:max-w-none print:px-0 print:pt-0 print:pb-8">
          <h1 className="font-serif text-[28px] leading-[1.15] tracking-[-0.02em] break-words select-text sm:text-[34px]">
            {note.title}
          </h1>
          <div className="text-text-2 mt-2 flex flex-wrap items-center gap-x-3 gap-y-2">
            <When
              date={note.startedAt}
              style="dayAndTime"
              after={` · ${duration(note.durationSeconds)}`}
            />
          </div>
          <div className="mt-3">
            <PeopleRow
              noteId={note.id}
              people={note.people}
              ownerName={note.ownerName}
              viewerId={viewerId}
              viewerName={viewerName}
            />
          </div>
          <div className="mt-10">
            {hasNote || note.transcript.length === 0 ? (
              <NoteBody body={note.body} people={note.people} />
            ) : (
              transcript
            )}
          </div>
        </article>
      </main>
      {hasNote && note.transcript.length > 0 && (
        <aside className="border-line bg-pane border-t lg:w-[380px] lg:shrink-0 lg:overflow-y-auto lg:border-t-0 lg:border-l print:w-auto print:overflow-visible print:border-l-0 print:bg-transparent">
          <div className="flex h-[52px] items-center px-4 text-[13px] font-semibold sm:px-6 print:px-0">
            Transcript
          </div>
          <div className="px-4 pb-8 sm:px-6 print:px-0">{transcript}</div>
        </aside>
      )}
    </div>
  );
}
