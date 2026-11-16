import "server-only";

import { and, eq, like, sql } from "drizzle-orm";

import { db } from "~/server/db";
import { notes } from "~/server/db/schema";
import { fail, type SpaceSummary, visibleNotes } from "~/server/library";

import { folderPaths } from "./format";

// AI apps name things the way people do: a note by its ID, link or the Mac's
// short ID, a space or folder by name, a person by name or email. Each of
// these finds exactly one or says why not.

const lower = (s: string) => s.trim().toLowerCase();

/**
 * A note ID from a full ID, a link to /notes/<id>, `W-1a2b3c4d` (the Mac's
 * short form for notes on the server) or `T42` (a topic on this person's
 * Mac that they shared). Access is checked by whoever reads it next.
 */
export async function resolveNoteId(userId: string, input: string) {
  let text = input.trim();
  const link = /\/notes\/([^/?#\s]+)/.exec(text);
  if (link) text = decodeURIComponent(link[1]!);
  const short = /^W-([0-9a-f]{8})$/i.exec(text);
  if (short) {
    const rows = await db
      .select({ id: notes.id })
      .from(notes)
      .where(
        and(
          await visibleNotes(userId),
          sql`lower(replace(${notes.id}, '-', '')) LIKE ${`${short[1]!.toLowerCase()}%`}`,
        ),
      )
      .limit(2);
    if (rows.length === 0) fail("NOT_FOUND", `No note ${text}`);
    if (rows.length > 1)
      fail("BAD_REQUEST", `${text} matches several notes; use the full ID`);
    return rows[0]!.id;
  }
  const topic = /^T(\d+)$/i.exec(text);
  if (topic) {
    const rows = await db
      .select({ id: notes.id })
      .from(notes)
      .where(
        and(eq(notes.ownerId, userId), like(notes.sourceKey, `%:${topic[1]}`)),
      )
      .limit(2);
    if (rows.length === 0) {
      fail(
        "NOT_FOUND",
        `${text} isn't on the server. Topics only reach the server once they're shared; use the Mac's tools for it.`,
      );
    }
    if (rows.length > 1)
      fail(
        "BAD_REQUEST",
        `${text} matches notes from several Macs; use the full ID`,
      );
    return rows[0]!.id;
  }
  if (!text) fail("BAD_REQUEST", "Which note?");
  return text;
}

export function resolveSpace(spaces: SpaceSummary[], input: string) {
  const byId = spaces.find((s) => s.id === input.trim());
  if (byId) return byId;
  const named = spaces.filter((s) => lower(s.name) === lower(input));
  if (named.length === 1) return named[0]!;
  if (named.length > 1) {
    fail(
      "BAD_REQUEST",
      `Several spaces are called ${input}; use the ID: ${named.map((s) => s.id).join(", ")}`,
    );
  }
  fail(
    "NOT_FOUND",
    `No space ${input}. Spaces you're in: ${spaces.map((s) => s.name).join(", ") || "none"}`,
  );
}

/**
 * A folder by ID, by path ("Product / Roadmap / Q3" or "Roadmap/Q3"), or by
 * name when only one folder has it, optionally within one space.
 */
export function resolveFolder(
  spaces: SpaceSummary[],
  input: string,
  within?: SpaceSummary,
) {
  const all = (within ? [within] : spaces).flatMap((space) =>
    space.folders.map((folder) => ({ space, folder })),
  );
  const byId = all.find((f) => f.folder.id === input.trim());
  if (byId) return byId;
  const paths = folderPaths(spaces);
  const wanted = input
    .split("/")
    .map((p) => lower(p))
    .filter(Boolean)
    .join(" / ");
  const matches = all.filter(({ folder }) => {
    const path = lower(paths.get(folder.id) ?? "");
    return path === wanted || path.endsWith(` / ${wanted}`);
  });
  if (matches.length === 1) return matches[0]!;
  if (matches.length > 1) {
    fail(
      "BAD_REQUEST",
      `Several folders match ${input}: ${matches.map((m) => `${paths.get(m.folder.id)} (id ${m.folder.id})`).join("; ")}`,
    );
  }
  fail(
    "NOT_FOUND",
    `No folder ${input} that you can see${within ? ` in ${within.name}` : ""}`,
  );
}

type Member = { id: string; name: string | null; email: string };

export function resolvePerson(people: Member[], input: string) {
  const text = lower(input);
  const exact = people.find(
    (p) => p.id === input.trim() || lower(p.email) === text,
  );
  if (exact) return exact;
  for (const test of [
    (p: Member) => lower(p.name ?? "") === text,
    (p: Member) => lower(p.name ?? "").split(" ")[0] === text,
    (p: Member) => lower(p.email).split("@")[0] === text,
  ]) {
    const found = people.filter(test);
    if (found.length === 1) return found[0]!;
    if (found.length > 1) {
      fail(
        "BAD_REQUEST",
        `Several people match ${input}: ${found.map((p) => p.email).join(", ")}`,
      );
    }
  }
  fail("NOT_FOUND", `Nobody called ${input} has signed in to Hobola`);
}
