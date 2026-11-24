import { type Metadata } from "next";
import { notFound } from "next/navigation";

import { NoteView } from "~/app/_components/NoteView";
import { ToastProvider } from "~/app/_components/Toast";
import { callTitle, canRead, linkPreview } from "~/server/library";

import { openShared } from "../open";

export async function generateMetadata({
  params,
}: {
  params: Promise<{ token: string }>;
}): Promise<Metadata> {
  const { token } = await params;
  const title = (await linkPreview(token))?.title ?? "Shared note";
  return { title, robots: { index: false } };
}

/** One note of a call's link, opened from the call's page. */
export default async function SharedCallNotePage({
  params,
}: {
  params: Promise<{ token: string; noteId: string }>;
}) {
  const { token, noteId } = await params;
  const opened = await openShared(token, `/s/${token}/${noteId}`);
  if (opened.kind === "page") return opened.page;
  const { result, userId } = opened;
  const note = result.notes.find((n) => n.id === noteId);
  // Only a call's link opens its notes one at a time.
  if (!note || result.notes.length < 2) notFound();
  const member = userId && (await canRead(userId, note.id));
  return (
    <ToastProvider>
      <div className="lg:h-dvh print:h-auto">
        <NoteView
          note={note}
          viewerId={member ? userId : null}
          header={
            <a href={`/s/${token}`} className="hover:underline">
              {callTitle(result.notes)}
            </a>
          }
        />
      </div>
    </ToastProvider>
  );
}
