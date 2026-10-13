import { SpaceView } from "~/app/_components/SpaceView";
import { api, HydrateClient } from "~/trpc/server";

export default async function FolderPage({
  params,
}: {
  params: Promise<{ spaceId: string; folderId: string }>;
}) {
  const { spaceId, folderId } = await params;
  void api.notes.list.prefetch({ kind: "folder", spaceId, folderId });
  return (
    <HydrateClient>
      <SpaceView spaceId={spaceId} folderId={folderId} />
    </HydrateClient>
  );
}
