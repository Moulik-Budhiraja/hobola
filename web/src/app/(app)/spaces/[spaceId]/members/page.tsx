import Link from "next/link";
import { notFound } from "next/navigation";

import { Members } from "~/app/_components/Members";
import { Page } from "~/app/_components/Page";
import { spacesFor } from "~/server/library";
import { requireUser } from "~/server/session";

export default async function MembersPage({
  params,
}: {
  params: Promise<{ spaceId: string }>;
}) {
  const { spaceId } = await params;
  const user = await requireUser(`/spaces/${spaceId}/members`);
  const space = (await spacesFor(user.id)).find((s) => s.id === spaceId);
  if (!space) notFound();
  return (
    <Page
      title={
        <>
          <Link
            href={`/spaces/${spaceId}`}
            className="text-text-2 mb-1 block font-sans text-[13px] tracking-normal hover:underline"
          >
            {space.name}
          </Link>
          Members
        </>
      }
    >
      <Members
        spaceId={spaceId}
        viewerId={user.id}
        isOwner={space.role === "owner"}
      />
    </Page>
  );
}
