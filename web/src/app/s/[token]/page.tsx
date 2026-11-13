import { type Metadata } from "next";
import { headers } from "next/headers";
import { notFound, redirect } from "next/navigation";
import { userAgent } from "next/server";

import { NoteView } from "~/app/_components/NoteView";
import { ToastProvider } from "~/app/_components/Toast";
import { auth } from "~/server/auth";
import { canRead, linkPreview, openLink } from "~/server/library";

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

/** Link previews in chat apps, which never sign in. */
async function isLinkPreview() {
  const agent = userAgent({ headers: await headers() });
  return agent.isBot || /TelegramBot|Iframely|Embedly/i.test(agent.ua);
}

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
  // Previews get this page's card instead of the sign-in page's.
  if (result.state === "needsSignIn" && !(await isLinkPreview()))
    redirect(`/signin?callbackUrl=${encodeURIComponent(`/s/${token}`)}`);
  if (result.state === "needsSignIn" || result.state === "denied") {
    return (
      <main className="text-text-2 flex min-h-dvh items-center justify-center px-4">
        {result.state === "denied"
          ? "This note is only for people in its space."
          : "Sign in to read this note."}
      </main>
    );
  }
  const note = result.note;
  const member = userId && (await canRead(userId, note.id));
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
