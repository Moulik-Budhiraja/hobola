import { MembersView } from "~/app/_components/Members";
import { api, HydrateClient } from "~/trpc/server";

export const metadata = { title: "Members" };

export default async function MembersPage({
  params,
}: {
  params: Promise<{ spaceId: string }>;
}) {
  const { spaceId } = await params;
  // Waited for: if it's refused, it stays here rather than reaching the
  // browser as a failed request. The page says Not found from the spaces.
  await api.spaces.members.prefetch({ id: spaceId });
  return (
    <HydrateClient>
      <MembersView spaceId={spaceId} />
    </HydrateClient>
  );
}
