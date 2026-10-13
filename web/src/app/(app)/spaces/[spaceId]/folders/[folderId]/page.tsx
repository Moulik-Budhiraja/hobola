import Link from "next/link";
import { notFound } from "next/navigation";

import { FolderActions } from "~/app/_components/FolderActions";
import { FolderGrid } from "~/app/_components/FolderGrid";
import { childrenOf } from "~/app/_components/folders";
import { NoteList } from "~/app/_components/NoteList";
import { Page } from "~/app/_components/Page";
import { folderPath, notesIn, spacesFor } from "~/server/library";
import { requireUser } from "~/server/session";

export default async function FolderPage({
  params,
}: {
  params: Promise<{ spaceId: string; folderId: string }>;
}) {
  const { spaceId, folderId } = await params;
  const user = await requireUser(`/spaces/${spaceId}/folders/${folderId}`);
  const space = (await spacesFor(user.id)).find((s) => s.id === spaceId);
  const folder = space?.folders.find((f) => f.id === folderId);
  if (!space || !folder) notFound();
  const path = await folderPath(folderId);
  const parentHref = folder.parentId
    ? `/spaces/${spaceId}/folders/${folder.parentId}`
    : `/spaces/${spaceId}`;
  return (
    <Page
      title={
        <>
          <span className="text-text-2 mb-1 block font-sans text-[13px] tracking-normal">
            <Link href={`/spaces/${spaceId}`} className="hover:underline">
              {space.name}
            </Link>
            {path.slice(0, -1).map((f) => (
              <span key={f.id}>
                {" / "}
                <Link
                  href={`/spaces/${spaceId}/folders/${f.id}`}
                  className="hover:underline"
                >
                  {f.name}
                </Link>
              </span>
            ))}
          </span>
          {folder.name}
        </>
      }
      actions={
        <FolderActions
          spaceId={spaceId}
          folderId={folderId}
          parentHref={parentHref}
          isOwner={space.role === "owner"}
        />
      }
    >
      <FolderGrid
        spaceId={spaceId}
        folders={childrenOf(space.folders, folderId)}
      />
      <NoteList notes={await notesIn(spaceId, folderId)} />
    </Page>
  );
}
