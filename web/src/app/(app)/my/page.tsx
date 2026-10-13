import { MyNotesView } from "~/app/_components/HomeView";
import { api, HydrateClient } from "~/trpc/server";

export const metadata = { title: "My notes" };

export default function MyNotesPage() {
  void api.notes.list.prefetch({ kind: "mine" });
  return (
    <HydrateClient>
      <MyNotesView />
    </HydrateClient>
  );
}
