import { SpaceView } from "~/app/_components/SpaceView";
import { api, HydrateClient } from "~/trpc/server";

export default async function FolderPage({
  params,
}: {
  params: Promise<{ spaceId: string; folderId: string }>;
}) {
  const { spaceId, folderId } = await params;
  // Waited for: if it's refused, it stays here rather than reaching the
  // browser as a failed request. The page says Not found from the spaces.
  await api.notes.list.prefetch({ kind: "folder", spaceId, folderId });
  return (
    <HydrateClient>
      <SpaceView spaceId={spaceId} folderId={folderId} />
    </HydrateClient>
  );
}
