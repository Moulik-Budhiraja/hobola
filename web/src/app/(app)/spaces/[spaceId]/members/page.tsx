import { MembersView } from "~/app/_components/Members";
import { api, HydrateClient } from "~/trpc/server";

export const metadata = { title: "Members" };

export default async function MembersPage({
  params,
}: {
  params: Promise<{ spaceId: string }>;
}) {
  const { spaceId } = await params;
  void api.spaces.members.prefetch({ id: spaceId });
  return (
    <HydrateClient>
      <MembersView spaceId={spaceId} />
    </HydrateClient>
  );
}
