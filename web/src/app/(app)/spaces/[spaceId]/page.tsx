import { notFound } from "next/navigation";

import { FolderActions } from "~/app/_components/FolderActions";
import { FolderGrid } from "~/app/_components/FolderGrid";
import { childrenOf } from "~/app/_components/folders";
import { NoteList } from "~/app/_components/NoteList";
import { Page } from "~/app/_components/Page";
import { notesIn, spacesFor } from "~/server/library";
import { requireUser } from "~/server/session";

export default async function SpacePage({
  params,
}: {
  params: Promise<{ spaceId: string }>;
}) {
  const { spaceId } = await params;
  const user = await requireUser(`/spaces/${spaceId}`);
  const space = (await spacesFor(user.id)).find((s) => s.id === spaceId);
  if (!space) notFound();
  return (
    <Page
      title={space.name}
      actions={
        <FolderActions
          spaceId={space.id}
          folderId={null}
          parentHref="/"
          isOwner={space.role === "owner"}
        />
      }
    >
      <FolderGrid
        spaceId={space.id}
        folders={childrenOf(space.folders, null)}
      />
      <NoteList notes={await notesIn(space.id, null)} />
    </Page>
  );
}
