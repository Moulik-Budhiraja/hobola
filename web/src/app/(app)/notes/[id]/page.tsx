import Link from "next/link";
import { notFound } from "next/navigation";

import { NoteView } from "~/app/_components/NoteView";
import { OwnerTools } from "~/app/_components/OwnerTools";
import { canRead, noteDetail, spacesFor } from "~/server/library";
import { requireUser } from "~/server/session";

export async function generateMetadata({
  params,
}: {
  params: Promise<{ id: string }>;
}) {
  const { id } = await params;
  const user = await requireUser(`/notes/${id}`);
  if (!(await canRead(user.id, id))) return {};
  return { title: (await noteDetail(id))?.title };
}

export default async function NotePage({
  params,
}: {
  params: Promise<{ id: string }>;
}) {
  const { id } = await params;
  const user = await requireUser(`/notes/${id}`);
  if (!(await canRead(user.id, id))) notFound();
  const note = (await noteDetail(id))!;
  const isOwner = note.ownerId === user.id;
  const folder = note.folderPath.at(-1);
  return (
    <NoteView
      note={note}
      viewerId={user.id}
      header={
        note.spaceId ? (
          <Link
            href={
              folder
                ? `/spaces/${note.spaceId}/folders/${folder.id}`
                : `/spaces/${note.spaceId}`
            }
            className="hover:underline"
          >
            {[note.spaceName, ...note.folderPath.map((f) => f.name)].join(
              " / ",
            )}
            {!isOwner && ` · ${note.ownerName}`}
          </Link>
        ) : (
          <Link href="/my" className="hover:underline">
            My notes
          </Link>
        )
      }
      tools={
        isOwner ? (
          <OwnerTools
            noteId={note.id}
            spaceId={note.spaceId}
            folderId={note.folderId}
            spaces={await spacesFor(user.id)}
          />
        ) : undefined
      }
    />
  );
}
