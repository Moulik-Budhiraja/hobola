import { HomeView } from "~/app/_components/HomeView";
import { api, HydrateClient } from "~/trpc/server";

export default function Home() {
  void api.notes.list.prefetch({ kind: "recent" });
  return (
    <HydrateClient>
      <HomeView />
    </HydrateClient>
  );
}
