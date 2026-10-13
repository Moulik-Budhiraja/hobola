import { notFound, redirect } from "next/navigation";

import { NoteView } from "~/app/_components/NoteView";
import { auth } from "~/server/auth";
import { canRead, openLink } from "~/server/library";

export const metadata = { title: "Shared note", robots: { index: false } };

export default async function SharedNotePage({
  params,
}: {
  params: Promise<{ token: string }>;
}) {
  const { token } = await params;
  const session = await auth();
  const userId = session?.user.id ?? null;
  const result = await openLink(token, userId);
  if (result.state === "missing") notFound();
  if (result.state === "needsSignIn")
    redirect(`/signin?callbackUrl=${encodeURIComponent(`/s/${token}`)}`);
  if (result.state === "denied") {
    return (
      <main className="text-text-2 flex min-h-dvh items-center justify-center px-4">
        This note is only for people in its space.
      </main>
    );
  }
  const note = result.note;
  const member = userId && (await canRead(userId, note.id));
  return (
    <div className="h-dvh">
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
  );
}
