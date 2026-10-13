import { NoteScreen } from "~/app/_components/NoteScreen";
import { api, HydrateClient } from "~/trpc/server";

export default async function NotePage({
  params,
}: {
  params: Promise<{ id: string }>;
}) {
  const { id } = await params;
  void api.notes.get.prefetch({ id });
  void api.notes.links.prefetch({ id });
  return (
    <HydrateClient>
      <NoteScreen id={id} />
    </HydrateClient>
  );
}
