import "server-only";

import { and, desc, eq, inArray, sql, type SQL } from "drizzle-orm";

import { writeNames } from "~/app/_components/markdown";
import { matchRanges, queryWords, wordMatch } from "~/app/_components/match";
import { db } from "~/server/db";
import { notes, users } from "~/server/db/schema";
import {
  isUnsorted,
  type NoteListItem,
  peopleOf,
  type Person,
  visibleNotes,
  whoWasThere,
} from "~/server/library";

// Search over the notes someone can see and what was said in them, for the
// website and the iPhone.
//
// Nothing is indexed. Each search reads the titles and bodies of the notes
// the person can see and scores them here, and asks SQLite for the
// transcripts that contain every word before reading their lines. That is
// tens of milliseconds with a few hundred notes and a few hundred with 3,000
// long ones, and it leaves no second copy of anyone's words to keep in step
// with the notes and with who may see them, which a full-text index would.

export type SearchResults = {
  /** Notes whose title, people or text match, best first. */
  notes: (NoteListItem & {
    /** A piece of the note around the match, or null when only its title or people matched. */
    snippet: string | null;
  })[];
  /** Lines that match, by the note they were said in. */
  said: {
    note: NoteListItem;
    lines: {
      /** Who said it, by the name the note shows, or null when nobody was identified. */
      speaker: string | null;
      start: string;
      text: string;
    }[];
    /** How many more lines matched than are here. */
    more: number;
  }[];
};

const maxNotes = 20;
const maxSaid = 10;
const maxLines = 3;
/** How many transcripts are read at a time, newest first. */
const transcriptBatch = 200;

export async function searchNotes(
  userId: string,
  query: string,
): Promise<SearchResults> {
  const words = queryWords(query.slice(0, 200));
  if (words.length === 0) return { notes: [], said: [] };

  // Only ever the notes this person can see, by the rule the lists use.
  const visible = await visibleNotes(userId);
  const rows = await db
    .select({
      id: notes.id,
      title: notes.title,
      spaceId: notes.spaceId,
      folderId: notes.folderId,
      ownerId: notes.ownerId,
      ownerName: users.name,
      startedAt: notes.startedAt,
      durationSeconds: notes.durationSeconds,
      sourceKey: notes.sourceKey,
      body: notes.body,
    })
    .from(notes)
    .innerJoin(users, eq(users.id, notes.ownerId))
    .where(visible);
  if (rows.length === 0) return { notes: [], said: [] };

  const peopleIn = new Map<string, Person[]>();
  for (const person of await peopleOf(visible)) {
    const list = peopleIn.get(person.noteId);
    if (list) list.push(person);
    else peopleIn.set(person.noteId, [person]);
  }
  const items = new Map<string, NoteListItem>();
  const hits: {
    item: NoteListItem;
    matched: number;
    score: number;
    /** The note's plain text when a word is in it. */
    text: string | null;
  }[] = [];
  for (const { body, sourceKey, ...row } of rows) {
    const people = peopleIn.get(row.id) ?? [];
    const item = {
      ...row,
      unsorted: isUnsorted(sourceKey),
      ...whoWasThere(people),
    };
    items.set(row.id, item);
    const title = row.title.toLowerCase();
    const names = people
      .filter((p) => p.handle.startsWith("S"))
      .map((p) => `${p.fullName} ${p.label}`)
      .join(" ")
      .toLowerCase();
    // A body is only made plain when it could match.
    const rough = body.toLowerCase();
    const text =
      rough.includes("@") || words.some((w) => rough.includes(w))
        ? plain(body, people)
        : "";
    const lower = text.toLowerCase();
    let matched = 0;
    let score = 0;
    let inBody = false;
    for (const word of words) {
      // The same weights as the Mac's search: titles count most, then people.
      const inTitle = wordMatch(title, word);
      const inNames = wordMatch(names, word);
      const inText = text ? wordMatch(lower, word) : 0;
      if (inTitle + inNames + inText === 0) continue;
      matched += 1;
      score += inTitle * 8 + inNames * 3 + inText;
      inBody ||= inText > 0;
    }
    if (matched === 0) continue;
    hits.push({ item, matched, score, text: inBody ? text : null });
  }
  // Notes with every word, or with some of them when none has them all.
  const complete = hits.filter((h) => h.matched === words.length);
  const found = (complete.length > 0 ? complete : hits)
    .sort(
      (a, b) =>
        b.matched - a.matched ||
        b.score - a.score ||
        b.item.startedAt.getTime() - a.item.startedAt.getTime(),
    )
    .slice(0, maxNotes)
    .map((h) => ({
      ...h.item,
      snippet: h.text === null ? null : snippet(h.text, words),
    }));

  return {
    notes: found,
    said: await said(visible, words, items, peopleIn),
  };
}

/**
 * The lines that have every word, by note. SQLite first leaves out the
 * transcripts that don't contain the words at all, so only likely notes are
 * read line by line.
 */
async function said(
  visible: SQL,
  words: string[],
  items: Map<string, NoteListItem>,
  peopleIn: Map<string, Person[]>,
): Promise<SearchResults["said"]> {
  // LIKE ignores case only for ASCII, so other words are left to the lines.
  const contains = words
    .filter((w) => /^[a-z0-9]+$/.test(w))
    .map((w) => sql`${notes.transcript} LIKE ${`%${w}%`}`);
  const groups: {
    note: NoteListItem;
    best: number;
    lines: { speaker: string | null; start: string; text: string }[];
    more: number;
  }[] = [];
  // A transcript can contain the words without any line saying them, such
  // as "start" in every line's JSON, so batches are read until enough
  // notes have lines that do, or there are no more.
  for (let offset = 0; groups.length < maxSaid; offset += transcriptBatch) {
    const likely = await db
      .select({ id: notes.id })
      .from(notes)
      .where(and(visible, ...contains))
      .orderBy(desc(notes.startedAt), notes.id)
      .limit(transcriptBatch)
      .offset(offset);
    if (likely.length === 0) break;
    const candidates = await db
      .select({ id: notes.id, transcript: notes.transcript })
      .from(notes)
      .where(
        inArray(
          notes.id,
          likely.map((n) => n.id),
        ),
      );
    groups.push(...matchLines(candidates, words, items, peopleIn));
    if (likely.length < transcriptBatch) break;
  }
  return groups
    .sort(
      (a, b) =>
        b.best - a.best ||
        b.note.startedAt.getTime() - a.note.startedAt.getTime(),
    )
    .slice(0, maxSaid)
    .map(({ note, lines, more }) => ({ note, lines, more }));
}

/** The notes among these whose lines have every word, with their best lines. */
function matchLines(
  candidates: {
    id: string;
    transcript: (typeof notes.$inferSelect)["transcript"];
  }[],
  words: string[],
  items: Map<string, NoteListItem>,
  peopleIn: Map<string, Person[]>,
) {
  const groups: {
    note: NoteListItem;
    best: number;
    lines: { speaker: string | null; start: string; text: string }[];
    more: number;
  }[] = [];
  for (const candidate of candidates) {
    const note = items.get(candidate.id);
    if (!note) continue;
    const matches: {
      order: number;
      score: number;
      line: (typeof candidate.transcript)[number]["lines"][number];
    }[] = [];
    let order = 0;
    for (const conversation of candidate.transcript) {
      for (const line of conversation.lines) {
        order += 1;
        const lower = line.text.toLowerCase();
        let score = 0;
        for (const word of words) {
          const match = lower.includes(word) ? wordMatch(lower, word) : 0;
          if (match === 0) {
            score = 0;
            break;
          }
          score += match;
        }
        if (score > 0) matches.push({ order, score, line });
      }
    }
    if (matches.length === 0) continue;
    const people = peopleIn.get(candidate.id) ?? [];
    // The best lines, shown in the order they were said.
    const shown = [...matches]
      .sort((a, b) => b.score - a.score || a.order - b.order)
      .slice(0, maxLines)
      .sort((a, b) => a.order - b.order);
    groups.push({
      note,
      best: shown.reduce((best, m) => Math.max(best, m.score), 0),
      lines: shown.map(({ line }) => ({
        speaker: people.find((p) => p.handle === line.speaker)?.name ?? null,
        start: line.start,
        text: excerpt(line.text, words, 240),
      })),
      more: matches.length - shown.length,
    });
  }
  return groups;
}

/**
 * A note's Markdown as one line of plain text: names for `@S2` handles, and
 * no headings, bullets, emphasis or link addresses. Lines are joined with a
 * dot, like the Mac's search.
 */
function plain(body: string, people: Person[]) {
  return writeNames(body, people)
    .split(/\r?\n/)
    .map((line) =>
      line
        .trim()
        .replace(/^(#+|[-*+]|\d+[.)]|>)\s+/, "")
        .replace(/^\[[ xX]\]\s+/, "")
        .replace(/!?\[([^\]]*)\]\([^)]*\)/g, "$1")
        .replace(/\*\*|__|`/g, "")
        .trim(),
    )
    .filter(Boolean)
    .join(" · ");
}

/** The part of a note's text with the most of the words in it. */
function snippet(text: string, words: string[]) {
  const ranges = matchRanges(text, words).slice(0, 200);
  if (ranges.length === 0) return null;
  const length = 160;
  let best = ranges[0]![0];
  let most = 0;
  for (const [start] of ranges) {
    const within = new Set(
      ranges
        .filter(([s, e]) => s >= start && e <= start + length)
        .map(([s, e]) => text.slice(s, e).toLowerCase()),
    ).size;
    if (within > most) {
      most = within;
      best = start;
    }
  }
  return cut(text, best - 40, best + length);
}

/** A long line shortened to the part around its first match. */
function excerpt(text: string, words: string[], length: number) {
  if (text.length <= length) return text;
  const first = matchRanges(text, words)[0]?.[0] ?? 0;
  return cut(text, first - length / 3, first + (length * 2) / 3);
}

/** A stretch of text ending on whole words, with an ellipsis where it was cut. */
function cut(text: string, from: number, to: number) {
  let start = Math.max(0, Math.floor(from));
  let end = Math.min(text.length, Math.floor(to));
  if (start > 0) {
    const space = text.indexOf(" ", start);
    start = space !== -1 && space < end ? space + 1 : start;
  }
  if (end < text.length) {
    const space = text.lastIndexOf(" ", end);
    end = space > start ? space : end;
  }
  return (
    (start > 0 ? "…" : "") +
    text.slice(start, end).trim() +
    (end < text.length ? "…" : "")
  );
}
