import "server-only";

import { duration } from "~/app/_components/format";
import { allowedDomain } from "~/server/domain";
import type { NoteListItem, SpaceSummary } from "~/server/library";

// Plain, compact text for AI apps to read: one line per thing, IDs they can
// pass back, and times in UTC.

export function when(date: Date | string) {
  const d = typeof date === "string" ? new Date(date) : date;
  return `${d.toISOString().slice(0, 16).replace("T", " ")} UTC`;
}

export function clock(date: Date | string) {
  const d = typeof date === "string" ? new Date(date) : date;
  return d.toISOString().slice(11, 19);
}

export const accessLabels = {
  space: "people who can see where it's filed",
  signedIn: `anyone signed in at ${allowedDomain}`,
  public: "anyone with the link",
} as const;

/** Each visible folder's path, "Product / Roadmap / Q3", by ID. */
export function folderPaths(spaces: SpaceSummary[]) {
  const paths = new Map<string, string>();
  for (const space of spaces) {
    const byId = new Map(space.folders.map((f) => [f.id, f]));
    for (const folder of space.folders) {
      const names: string[] = [];
      let at: (typeof space.folders)[number] | undefined = folder;
      while (at && names.length < 64) {
        names.unshift(at.name);
        at = at.parentId ? byId.get(at.parentId) : undefined;
      }
      paths.set(folder.id, [space.name, ...names].join(" / "));
    }
  }
  return paths;
}

/** Where a note is filed, in words. */
export function placeOf(
  note: { spaceId: string | null; folderId: string | null; unsorted: boolean },
  spaces: SpaceSummary[],
  paths = folderPaths(spaces),
) {
  if (note.unsorted) return "Not sorted yet (stays in its owner's My notes)";
  if (!note.spaceId) return "My notes only (not in a space)";
  if (note.folderId) {
    return paths.get(note.folderId) ?? "a folder you can't see";
  }
  return (
    spaces.find((s) => s.id === note.spaceId)?.name ?? "a space you're not in"
  );
}

export function noteLine(
  note: NoteListItem,
  userId: string,
  spaces: SpaceSummary[],
  paths: Map<string, string>,
) {
  const parts = [
    when(note.startedAt),
    duration(note.durationSeconds),
    note.ownerId === userId ? "yours" : `by ${note.ownerName ?? "someone"}`,
    placeOf(note, spaces, paths),
  ];
  if (note.people.length > 0) parts.push(`with ${note.people.join(", ")}`);
  return `- **${note.title}** · ${parts.join(" · ")} · id: ${note.id}`;
}
