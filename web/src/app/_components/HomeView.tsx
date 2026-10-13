"use client";

import { FileText, Lock, Users } from "lucide-react";

import { api } from "~/trpc/react";

import { NoteList } from "./NoteList";
import { Page } from "./Page";
import { PageHeader, plural } from "./ui";

/** The newest notes from My notes and every space. */
export function HomeView() {
  return (
    <Page>
      <div className="pt-4">
        <NoteList scope={{ kind: "recent" }} />
      </div>
    </Page>
  );
}

/** Every note this person's Macs have synced, wherever it's filed. */
export function MyNotesView() {
  const [notes] = api.notes.list.useSuspenseQuery({ kind: "mine" });
  const people = new Set(notes.flatMap((n) => n.people)).size;
  return (
    <Page>
      <PageHeader
        icon={Lock}
        title="My notes"
        meta={[
          { icon: FileText, text: plural(notes.length, "note") },
          { icon: Users, text: plural(people, "person", "people") },
        ]}
      />
      <div className="mt-12">
        <NoteList scope={{ kind: "mine" }} />
      </div>
    </Page>
  );
}
