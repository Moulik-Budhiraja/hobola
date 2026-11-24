import { type Metadata } from "next";

import { CallView } from "~/app/_components/CallView";
import { NoteView } from "~/app/_components/NoteView";
import { ToastProvider } from "~/app/_components/Toast";
import { callTitle, canRead, linkPreview, mergePeople } from "~/server/library";

import { openShared } from "./open";

export async function generateMetadata({
  params,
}: {
  params: Promise<{ token: string }>;
}): Promise<Metadata> {
  const { token } = await params;
  const preview = await linkPreview(token);
  const title = preview?.title ?? "Shared note";
  return {
    title,
    robots: { index: false },
    openGraph: { title, siteName: "Hobola", type: "article" },
    twitter: { card: "summary_large_image", title },
  };
}

export default async function SharedNotePage({
  params,
}: {
  params: Promise<{ token: string }>;
}) {
  const { token } = await params;
  const opened = await openShared(token, `/s/${token}`);
  if (opened.kind === "page") return opened.page;
  const { result, userId } = opened;
  const note = result.note;
  const member = userId && (await canRead(userId, note.id));
  if (result.notes.length > 1) {
    return (
      <ToastProvider>
        <div className="lg:h-dvh print:h-auto">
          <CallView
            title={callTitle(result.notes)}
            notes={result.notes}
            people={mergePeople(result.notes)}
            header={`Shared by ${note.ownerName}`}
            noteHref={(id) => `/s/${token}/${id}`}
          />
        </div>
      </ToastProvider>
    );
  }
  return (
    <ToastProvider>
      <div className="lg:h-dvh print:h-auto">
        <NoteView
          note={note}
          viewerId={member ? userId : null}
          header={
            member ? (
              <a href={`/notes/${note.id}`} className="hover:underline">
                {note.spaceName ?? "My notes"}
              </a>
            ) : (
              `Shared by ${note.ownerName}`
            )
          }
        />
      </div>
    </ToastProvider>
  );
}
