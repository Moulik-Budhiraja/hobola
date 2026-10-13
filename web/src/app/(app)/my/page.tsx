import { NoteList } from "~/app/_components/NoteList";
import { Page } from "~/app/_components/Page";
import { myNotes } from "~/server/library";
import { requireUser } from "~/server/session";

export const metadata = { title: "My notes" };

/** Every note this person's Macs have synced, shared or not. */
export default async function MyNotesPage() {
  const user = await requireUser("/my");
  return (
    <Page title="My notes">
      <NoteList notes={await myNotes(user.id)} showOwner={false} />
    </Page>
  );
}
