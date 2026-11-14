import { NoteScreen } from "~/app/_components/NoteScreen";
import { Page } from "~/app/_components/Page";
import { Missing } from "~/app/_components/Problem";
import { api, HydrateClient, refused } from "~/trpc/server";

export default async function NotePage({
  params,
}: {
  params: Promise<{ id: string }>;
}) {
  const { id } = await params;
  // Waited for, under the note's skeleton, to know whether it's this person's to see.
  await api.notes.get.prefetch({ id });
  if (refused()) {
    return (
      <Page>
        <Missing />
      </Page>
    );
  }
  return (
    <HydrateClient>
      <NoteScreen id={id} />
    </HydrateClient>
  );
}
