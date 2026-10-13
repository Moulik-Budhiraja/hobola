import { NoteList } from "~/app/_components/NoteList";
import { Page } from "~/app/_components/Page";
import { recentNotes } from "~/server/library";
import { requireUser } from "~/server/session";

export default async function Home() {
  const user = await requireUser();
  return (
    <Page title="Home">
      <NoteList notes={await recentNotes(user.id)} />
    </Page>
  );
}
