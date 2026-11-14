import { SpaceView } from "~/app/_components/SpaceView";
import { api, HydrateClient } from "~/trpc/server";

export default async function SpacePage({
  params,
}: {
  params: Promise<{ spaceId: string }>;
}) {
  const { spaceId } = await params;
  // Waited for: if it's refused, it stays here rather than reaching the
  // browser as a failed request. The page says Not found from the spaces.
  await api.notes.list.prefetch({ kind: "folder", spaceId, folderId: null });
  return (
    <HydrateClient>
      <SpaceView spaceId={spaceId} folderId={null} />
    </HydrateClient>
  );
}
