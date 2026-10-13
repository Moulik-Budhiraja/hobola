import { SpaceView } from "~/app/_components/SpaceView";
import { api, HydrateClient } from "~/trpc/server";

export default async function SpacePage({
  params,
}: {
  params: Promise<{ spaceId: string }>;
}) {
  const { spaceId } = await params;
  void api.notes.list.prefetch({ kind: "folder", spaceId, folderId: null });
  return (
    <HydrateClient>
      <SpaceView spaceId={spaceId} folderId={null} />
    </HydrateClient>
  );
}
