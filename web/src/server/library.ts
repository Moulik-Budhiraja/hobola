import "server-only";

import { createHash, randomBytes } from "node:crypto";
import { TRPCError } from "@trpc/server";
import {
  and,
  asc,
  count,
  desc,
  eq,
  inArray,
  isNull,
  or,
  type SQL,
} from "drizzle-orm";
import { z } from "zod";

import { firstName, speakerSlot } from "~/app/_components/format";
import { db } from "~/server/db";
import {
  folderMembers,
  folders,
  type LinkAccess,
  notePeople,
  notes,
  shareLinkNotes,
  shareLinks,
  spaceInvites,
  spaceMembers,
  spaces,
  type SpaceRole,
  users,
} from "~/server/db/schema";

// Everything the website and the Mac app read and change, with the access
// rules in one place. A space is visible only to its members. A folder is
// visible to everyone in its space unless it, or a folder above it, is
// restricted to certain members. Every note is in its owner's My notes, and
// is also visible to whoever can see where it's filed, or to anyone with a
// share link.

export function fail(code: TRPCError["code"], message?: string): never {
  throw new TRPCError({ code, message });
}

export async function roleIn(userId: string, spaceId: string) {
  const [row] = await db
    .select({ role: spaceMembers.role })
    .from(spaceMembers)
    .where(
      and(eq(spaceMembers.spaceId, spaceId), eq(spaceMembers.userId, userId)),
    );
  return row?.role ?? null;
}

export async function requireRole(
  userId: string,
  spaceId: string,
  roles: SpaceRole[] = ["owner", "member"],
) {
  const role = await roleIn(userId, spaceId);
  if (!role || !roles.includes(role)) fail("NOT_FOUND", "No such space");
  return role;
}

export type FolderNode = {
  id: string;
  name: string;
  parentId: string | null;
  /** Only some of the space's members can see it. */
  restricted: boolean;
  noteCount: number;
};

export type SpaceSummary = {
  id: string;
  name: string;
  role: SpaceRole;
  /** Notes at the top of the space, outside any folder. */
  noteCount: number;
  /** The folders this person can see. */
  folders: FolderNode[];
};

async function spaceIdsFor(userId: string) {
  const rows = await db
    .select({ spaceId: spaceMembers.spaceId })
    .from(spaceMembers)
    .where(eq(spaceMembers.userId, userId));
  return rows.map((r) => r.spaceId);
}

/**
 * The folders someone can see in these spaces, sorted by name: those with
 * no restricted folder above them that leaves them out.
 */
async function visibleFolders(userId: string, spaceIds: string[]) {
  if (spaceIds.length === 0) return [];
  const rows = await db
    .select({
      id: folders.id,
      name: folders.name,
      parentId: folders.parentId,
      spaceId: folders.spaceId,
      restricted: folders.restricted,
    })
    .from(folders)
    .where(inArray(folders.spaceId, spaceIds))
    .orderBy(asc(folders.name));
  const restricted = rows.filter((r) => r.restricted).map((r) => r.id);
  const allowed = new Set(
    restricted.length === 0
      ? []
      : (
          await db
            .select({ folderId: folderMembers.folderId })
            .from(folderMembers)
            .where(
              and(
                eq(folderMembers.userId, userId),
                inArray(folderMembers.folderId, restricted),
              ),
            )
        ).map((r) => r.folderId),
  );
  const byId = new Map(rows.map((r) => [r.id, r]));
  const seen = new Map<string, boolean>();
  const visible = (id: string, depth = 0): boolean => {
    const known = seen.get(id);
    if (known !== undefined) return known;
    const folder = byId.get(id);
    const result =
      !!folder &&
      depth < 64 &&
      (!folder.restricted || allowed.has(id)) &&
      (folder.parentId === null || visible(folder.parentId, depth + 1));
    seen.set(id, result);
    return result;
  };
  return rows.filter((r) => visible(r.id));
}

/** The spaces someone is in, with the folders they can see, sorted by name. */
export async function spacesFor(userId: string): Promise<SpaceSummary[]> {
  const rows = await db
    .select({ id: spaces.id, name: spaces.name, role: spaceMembers.role })
    .from(spaceMembers)
    .innerJoin(spaces, eq(spaces.id, spaceMembers.spaceId))
    .where(eq(spaceMembers.userId, userId))
    .orderBy(asc(spaces.name));
  if (rows.length === 0) return [];
  const spaceIds = rows.map((r) => r.id);
  const folderRows = await visibleFolders(userId, spaceIds);
  const counts = await db
    .select({
      spaceId: notes.spaceId,
      folderId: notes.folderId,
      count: count(),
    })
    .from(notes)
    .where(inArray(notes.spaceId, spaceIds))
    .groupBy(notes.spaceId, notes.folderId);
  const countOf = (spaceId: string, folderId: string | null) =>
    counts.find((c) => c.spaceId === spaceId && c.folderId === folderId)
      ?.count ?? 0;
  return rows.map((space) => ({
    ...space,
    noteCount: countOf(space.id, null),
    folders: folderRows
      .filter((f) => f.spaceId === space.id)
      .map(({ id, name, parentId, restricted }) => ({
        id,
        name,
        parentId,
        restricted,
        noteCount: countOf(space.id, id),
      })),
  }));
}

/** Fails unless the folder is in the space and this person can see it. */
export async function requireFolderVisible(
  userId: string,
  spaceId: string,
  folderId: string,
) {
  const visible = await visibleFolders(userId, [spaceId]);
  if (!visible.some((f) => f.id === folderId)) {
    fail("NOT_FOUND", "No such folder");
  }
}

/** Everyone who has signed in, for linking people and inviting to spaces. */
export async function members() {
  return db
    .select({
      id: users.id,
      name: users.name,
      email: users.email,
      image: users.image,
    })
    .from(users)
    .orderBy(asc(users.name));
}

// MARK: - Notes

export type NoteListItem = {
  id: string;
  title: string;
  spaceId: string | null;
  folderId: string | null;
  ownerId: string;
  ownerName: string | null;
  startedAt: Date;
  durationSeconds: number;
  /** "Not sorted yet", which can't be moved or shared. See `isUnsorted`. */
  unsorted: boolean;
  /** Who was there, everyone else before the owner. */
  people: string[];
  /**
   * The same people as avatars, in the hue their speaker number gives them,
   * or grey for the owner. The full name and the owner's label let the
   * iPhone app find each person among its own contacts.
   */
  faces: {
    name: string;
    slot: number | null;
    fullName: string;
    label: string;
  }[];
};

export function whoWasThere(people: Person[]) {
  const shown = people
    .filter((p) => p.handle.startsWith("S"))
    .sort((a, b) => Number(a.isOwner) - Number(b.isOwner));
  return {
    people: shown.map((p) => p.name),
    faces: shown.map((p) => ({
      name: p.name,
      slot: p.isOwner ? null : speakerSlot(p.handle),
      fullName: p.fullName,
      label: p.label,
    })),
  };
}

/** Where in some spaces this person can see notes: the tops and the folders they can see. */
async function visibleIn(userId: string, spaceIds: string[]) {
  if (spaceIds.length === 0) return undefined;
  const folderIds = (await visibleFolders(userId, spaceIds)).map((f) => f.id);
  return and(
    inArray(notes.spaceId, spaceIds),
    folderIds.length > 0
      ? or(isNull(notes.folderId), inArray(notes.folderId, folderIds))
      : isNull(notes.folderId),
  );
}

/**
 * Notes in a space that someone is in, newest first: everywhere in the space
 * they can see, or in one folder and the folders inside it.
 */
export async function notesIn(
  userId: string,
  spaceId: string,
  folderId: string | null = null,
) {
  await requireRole(userId, spaceId);
  if (folderId === null) {
    return listNotes(await visibleIn(userId, [spaceId]));
  }
  const visible = await visibleFolders(userId, [spaceId]);
  if (!visible.some((f) => f.id === folderId)) {
    fail("NOT_FOUND", "No such folder");
  }
  const inside = new Set([folderId]);
  for (let added = true; added;) {
    added = false;
    for (const folder of visible) {
      if (
        folder.parentId &&
        inside.has(folder.parentId) &&
        !inside.has(folder.id)
      ) {
        inside.add(folder.id);
        added = true;
      }
    }
  }
  return listNotes(
    and(eq(notes.spaceId, spaceId), inArray(notes.folderId, [...inside])),
  );
}

/** Someone's own notes, wherever they are. */
export async function myNotes(userId: string) {
  return listNotes(eq(notes.ownerId, userId));
}

/**
 * Every note someone can see: their own, wherever they are, and those in
 * their spaces outside the folders hidden from them. Home, the Mac's copies
 * and search all show exactly these.
 */
export async function visibleNotes(userId: string): Promise<SQL> {
  const mine = eq(notes.ownerId, userId);
  const shared = await visibleIn(userId, await spaceIdsFor(userId));
  return shared ? or(mine, shared)! : mine;
}

/** The newest of someone's own notes and the notes they can see in their spaces. */
export async function recentNotes(userId: string, limit = 100) {
  return listNotes(await visibleNotes(userId), limit);
}

async function listNotes(
  where: SQL | undefined,
  limit = 500,
): Promise<NoteListItem[]> {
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
    })
    .from(notes)
    .innerJoin(users, eq(users.id, notes.ownerId))
    .where(where)
    .orderBy(desc(notes.startedAt))
    .limit(limit);
  if (rows.length === 0) return [];
  const people = await peopleOf(rows.map((r) => r.id));
  return rows.map(({ sourceKey, ...row }) => ({
    ...row,
    unsorted: isUnsorted(sourceKey),
    ...whoWasThere(people.filter((p) => p.noteId === row.id)),
  }));
}

export type Person = {
  noteId: string;
  handle: string;
  /**
   * The first name of the account's name when linked, otherwise of the
   * owner's label. People in a note who share a first name get their full
   * names.
   */
  name: string;
  /** The account's full name when linked, otherwise the owner's label. */
  fullName: string;
  label: string;
  isOwner: boolean;
  memberId: string | null;
  memberImage: string | null;
  linkedBy: "owner" | "claim" | null;
};

/** The people in some notes: the notes with these IDs, or those a condition picks. */
export async function peopleOf(noteIds: string[] | SQL): Promise<Person[]> {
  const rows = await db
    .select({
      noteId: notePeople.noteId,
      handle: notePeople.handle,
      label: notePeople.label,
      isOwner: notePeople.isOwner,
      memberId: notePeople.memberId,
      linkedBy: notePeople.linkedBy,
      memberName: users.name,
      memberImage: users.image,
    })
    .from(notePeople)
    .leftJoin(users, eq(users.id, notePeople.memberId))
    .where(
      Array.isArray(noteIds)
        ? inArray(notePeople.noteId, noteIds)
        : inArray(
            notePeople.noteId,
            db.select({ id: notes.id }).from(notes).where(noteIds),
          ),
    );
  const people = rows.map((r) => ({
    noteId: r.noteId,
    handle: r.handle,
    fullName: r.memberName ?? r.label,
    shortName: firstName(r.memberName ?? r.label),
    label: r.label,
    isOwner: r.isOwner,
    memberId: r.memberId,
    memberImage: r.memberImage,
    linkedBy: r.linkedBy ?? null,
  }));
  // How many people in each note go by each short name.
  const sharing = new Map<string, number>();
  const key = (p: { noteId: string; shortName: string }) =>
    `${p.noteId}\n${p.shortName.toLowerCase()}`;
  for (const person of people) {
    sharing.set(key(person), (sharing.get(key(person)) ?? 0) + 1);
  }
  return people.map(({ shortName, ...person }) => ({
    ...person,
    name:
      sharing.get(key({ noteId: person.noteId, shortName }))! > 1
        ? person.fullName
        : shortName,
  }));
}

export async function canRead(userId: string | null, noteId: string) {
  const [note] = await db
    .select({
      ownerId: notes.ownerId,
      spaceId: notes.spaceId,
      folderId: notes.folderId,
    })
    .from(notes)
    .where(eq(notes.id, noteId));
  if (!note || !userId) return false;
  if (note.ownerId === userId) return true;
  if (note.spaceId === null || !(await roleIn(userId, note.spaceId))) {
    return false;
  }
  if (note.folderId === null) return true;
  const visible = await visibleFolders(userId, [note.spaceId]);
  return visible.some((f) => f.id === note.folderId);
}

// MARK: - Copies on the Mac

/**
 * Changes when anything the Mac keeps of a note changes: its text, where it
 * is, or who was there and what they're called.
 */
function noteVersion(
  note: {
    updatedAt: Date;
    spaceId: string | null;
    folderId: string | null;
  },
  people: Person[],
) {
  const who = people
    .map((p) => [p.handle, p.label, p.memberId, p.linkedBy, p.fullName, p.name])
    .sort((a, b) => String(a[0]).localeCompare(String(b[0])));
  return createHash("sha1")
    .update(
      JSON.stringify([
        note.updatedAt.getTime(),
        note.spaceId,
        note.folderId,
        who,
      ]),
    )
    .digest("hex")
    .slice(0, 16);
}

/**
 * Every note someone can see, their own and those in their spaces, with a
 * version for each. The Mac keeps a copy of each one and fetches those whose
 * version changed.
 */
export async function noteVersions(userId: string) {
  const rows = await db
    .select({
      id: notes.id,
      updatedAt: notes.updatedAt,
      spaceId: notes.spaceId,
      folderId: notes.folderId,
    })
    .from(notes)
    .where(await visibleNotes(userId));
  const people = rows.length > 0 ? await peopleOf(rows.map((r) => r.id)) : [];
  const byNote = new Map<string, Person[]>();
  for (const person of people) {
    byNote.set(person.noteId, [...(byNote.get(person.noteId) ?? []), person]);
  }
  return rows.map((row) => ({
    id: row.id,
    version: noteVersion(row, byNote.get(row.id) ?? []),
  }));
}

/** Full notes for the Mac's copies, leaving out any this person can't read. */
export async function notesForCopy(userId: string, noteIds: string[]) {
  const out: (NoteDetail & { version: string })[] = [];
  for (const id of noteIds) {
    if (!(await canRead(userId, id))) continue;
    const note = await noteDetail(id);
    if (note) out.push({ ...note, version: noteVersion(note, note.people) });
  }
  return out;
}

/** A full note for reading. Callers check access first. */
export async function noteDetail(noteId: string) {
  const [row] = await db
    .select({
      note: notes,
      ownerName: users.name,
      ownerEmail: users.email,
      spaceName: spaces.name,
    })
    .from(notes)
    .innerJoin(users, eq(users.id, notes.ownerId))
    .leftJoin(spaces, eq(spaces.id, notes.spaceId))
    .where(eq(notes.id, noteId));
  if (!row) return null;
  const path = row.note.folderId ? await folderPath(row.note.folderId) : [];
  return {
    ...row.note,
    ownerName: row.ownerName ?? row.ownerEmail,
    spaceName: row.spaceName,
    folderPath: path,
    people: await peopleOf([noteId]),
    unsorted: isUnsorted(row.note.sourceKey),
  };
}

export type NoteDetail = NonNullable<Awaited<ReturnType<typeof noteDetail>>>;

/** From the top folder down to this one. */
export async function folderPath(folderId: string) {
  const path: { id: string; name: string; parentId: string | null }[] = [];
  let next: string | null = folderId;
  while (next && path.length < 64) {
    const [folder] = await db
      .select({
        id: folders.id,
        name: folders.name,
        parentId: folders.parentId,
      })
      .from(folders)
      .where(eq(folders.id, next));
    if (!folder) break;
    path.unshift(folder);
    next = folder.parentId;
  }
  return path;
}

/** Makes a folder in a space this person is in, under one they can see. */
export async function createFolder(
  userId: string,
  input: {
    id?: string;
    spaceId: string;
    parentId: string | null;
    name: string;
  },
) {
  await requireRole(userId, input.spaceId);
  if (input.parentId) {
    await requireFolderVisible(userId, input.spaceId, input.parentId);
  }
  const [folder] = await db
    .insert(folders)
    .values({
      id: input.id,
      spaceId: input.spaceId,
      parentId: input.parentId,
      name: input.name,
    })
    .returning({ id: folders.id });
  return folder!;
}

// MARK: - Folder access

/** Who can see a folder: everyone in the space, or the members listed. */
export async function folderAccess(userId: string, folderId: string) {
  const [folder] = await db
    .select({ spaceId: folders.spaceId, restricted: folders.restricted })
    .from(folders)
    .where(eq(folders.id, folderId));
  if (!folder) fail("NOT_FOUND", "No such folder");
  await requireRole(userId, folder.spaceId);
  await requireFolderVisible(userId, folder.spaceId, folderId);
  const rows = await db
    .select({ userId: folderMembers.userId })
    .from(folderMembers)
    .where(eq(folderMembers.folderId, folderId));
  return {
    restricted: folder.restricted,
    memberIds: rows.map((r) => r.userId),
  };
}

/**
 * Opens a folder to its whole space, or restricts it to some of the space's
 * members. Whoever restricts it stays in, so nobody locks themselves out.
 */
export async function setFolderAccess(
  userId: string,
  folderId: string,
  restricted: boolean,
  memberIds: string[],
) {
  const [folder] = await db
    .select({ spaceId: folders.spaceId })
    .from(folders)
    .where(eq(folders.id, folderId));
  if (!folder) fail("NOT_FOUND", "No such folder");
  await requireRole(userId, folder.spaceId);
  await requireFolderVisible(userId, folder.spaceId, folderId);
  const inSpace = new Set(
    (
      await db
        .select({ userId: spaceMembers.userId })
        .from(spaceMembers)
        .where(eq(spaceMembers.spaceId, folder.spaceId))
    ).map((r) => r.userId),
  );
  const ids = restricted
    ? [...new Set([userId, ...memberIds])].filter((id) => inSpace.has(id))
    : [];
  await db.transaction(async (tx) => {
    await tx
      .update(folders)
      .set({ restricted })
      .where(eq(folders.id, folderId));
    await tx.delete(folderMembers).where(eq(folderMembers.folderId, folderId));
    if (ids.length > 0) {
      await tx
        .insert(folderMembers)
        .values(ids.map((id) => ({ folderId, userId: id })));
    }
  });
}

// MARK: - Publishing from the Mac

const isoDate = z.string().datetime({ offset: true });

export const publishInput = z.object({
  sourceKey: z.string().min(1).max(200),
  /** Null keeps it in the owner's My notes only. */
  spaceId: z.string().nullable(),
  folderId: z.string().nullable(),
  title: z.string().min(1).max(500),
  body: z.string().max(500_000),
  startedAt: isoDate,
  endedAt: isoDate,
  durationSeconds: z.number().int().min(0),
  transcript: z
    .array(
      z.object({
        start: isoDate,
        end: isoDate,
        lines: z.array(
          z.object({
            speaker: z.string().nullable(),
            start: isoDate,
            text: z.string(),
            aside: z.boolean(),
          }),
        ),
      }),
    )
    .max(10_000),
  people: z
    .array(
      z.object({
        handle: z.string().min(1).max(40),
        label: z.string().max(200),
        isOwner: z.boolean(),
        memberId: z.string().nullable(),
      }),
    )
    .max(500),
});

export type PublishInput = z.infer<typeof publishInput>;

/**
 * The Mac's "Not sorted yet": speech the segmenter hasn't put in a topic.
 * Later speech keeps replacing what's in it, so it stays in its owner's My
 * notes and never gets a space or a share link. The Mac sends it as thread -1.
 */
export function isUnsorted(sourceKey: string) {
  return sourceKey.endsWith(":-1");
}

/** Adds or replaces a note from the Mac. */
export async function publish(ownerId: string, input: PublishInput) {
  if (isUnsorted(input.sourceKey)) {
    input = { ...input, spaceId: null, folderId: null };
  }
  if (input.spaceId) {
    await requireRole(ownerId, input.spaceId);
    if (input.folderId) {
      await requireFolderVisible(ownerId, input.spaceId, input.folderId);
    }
  }
  const values = {
    spaceId: input.spaceId,
    folderId: input.spaceId ? input.folderId : null,
    title: input.title,
    body: input.body,
    transcript: input.transcript,
    startedAt: new Date(input.startedAt),
    endedAt: new Date(input.endedAt),
    durationSeconds: input.durationSeconds,
    updatedAt: new Date(),
  };
  const [existing] = await db
    .select({ id: notes.id })
    .from(notes)
    .where(
      and(eq(notes.ownerId, ownerId), eq(notes.sourceKey, input.sourceKey)),
    );
  let noteId: string;
  if (existing) {
    noteId = existing.id;
    await db.update(notes).set(values).where(eq(notes.id, noteId));
  } else {
    const [created] = await db
      .insert(notes)
      .values({ ...values, ownerId, sourceKey: input.sourceKey })
      .returning({ id: notes.id });
    noteId = created!.id;
  }

  // People. A link someone made by claiming themselves stays until the owner
  // links that person to someone else.
  const previous = await db
    .select()
    .from(notePeople)
    .where(eq(notePeople.noteId, noteId));
  const knownMembers = new Set((await members()).map((m) => m.id));
  await db.delete(notePeople).where(eq(notePeople.noteId, noteId));
  const now = new Date();
  const rows = input.people.map((person) => {
    const before = previous.find((p) => p.handle === person.handle);
    const memberId = person.isOwner
      ? ownerId
      : person.memberId && knownMembers.has(person.memberId)
        ? person.memberId
        : null;
    if (!memberId && before?.linkedBy === "claim") {
      return { ...before, label: person.label, isOwner: person.isOwner };
    }
    return {
      noteId,
      handle: person.handle,
      label: person.label,
      isOwner: person.isOwner,
      memberId,
      linkedBy: memberId ? ("owner" as const) : null,
      linkedAt:
        memberId && before?.memberId === memberId
          ? before.linkedAt
          : memberId
            ? now
            : null,
    };
  });
  if (rows.length > 0) await db.insert(notePeople).values(rows);
  return noteId;
}

export async function unpublish(ownerId: string, sourceKey: string) {
  const [note] = await db
    .select({ id: notes.id })
    .from(notes)
    .where(and(eq(notes.ownerId, ownerId), eq(notes.sourceKey, sourceKey)));
  if (note) await deleteNotes([note.id]);
}

// SQLite only enforces foreign keys per connection, and the client opens new
// connections, so deletes clear dependent rows themselves.

export async function deleteNotes(noteIds: string[]) {
  if (noteIds.length === 0) return;
  await db.delete(notePeople).where(inArray(notePeople.noteId, noteIds));
  await db
    .delete(shareLinkNotes)
    .where(inArray(shareLinkNotes.noteId, noteIds));
  // A call's link keeps working with the notes it has left.
  const links = await db
    .select({ id: shareLinks.id })
    .from(shareLinks)
    .where(inArray(shareLinks.noteId, noteIds));
  for (const link of links) {
    const [next] = await db
      .select({ noteId: shareLinkNotes.noteId })
      .from(shareLinkNotes)
      .where(eq(shareLinkNotes.linkId, link.id))
      .orderBy(asc(shareLinkNotes.position))
      .limit(1);
    if (next) {
      await db
        .update(shareLinks)
        .set({ noteId: next.noteId })
        .where(eq(shareLinks.id, link.id));
    } else {
      await db.delete(shareLinkNotes).where(eq(shareLinkNotes.linkId, link.id));
      await db.delete(shareLinks).where(eq(shareLinks.id, link.id));
    }
  }
  await db.delete(notes).where(inArray(notes.id, noteIds));
}

/** Deletes a space. Its notes go back to their owners' My notes. */
export async function deleteSpace(spaceId: string) {
  await db
    .update(notes)
    .set({ spaceId: null, folderId: null })
    .where(eq(notes.spaceId, spaceId));
  const folderIds = (
    await db
      .select({ id: folders.id })
      .from(folders)
      .where(eq(folders.spaceId, spaceId))
  ).map((f) => f.id);
  if (folderIds.length > 0) {
    await db
      .delete(folderMembers)
      .where(inArray(folderMembers.folderId, folderIds));
  }
  await db.delete(folders).where(eq(folders.spaceId, spaceId));
  await db.delete(spaceInvites).where(eq(spaceInvites.spaceId, spaceId));
  await db.delete(spaceMembers).where(eq(spaceMembers.spaceId, spaceId));
  await db.delete(spaces).where(eq(spaces.id, spaceId));
}

export async function requireOwnNote(userId: string, noteId: string) {
  const [note] = await db
    .select({
      ownerId: notes.ownerId,
      spaceId: notes.spaceId,
      sourceKey: notes.sourceKey,
    })
    .from(notes)
    .where(eq(notes.id, noteId));
  if (note?.ownerId !== userId) fail("NOT_FOUND", "No such note");
  return note;
}

/** The owner's note, unless it's "Not sorted yet", which can't be moved or shared. */
export async function requireShareableNote(userId: string, noteId: string) {
  const note = await requireOwnNote(userId, noteId);
  if (note && isUnsorted(note.sourceKey)) {
    fail("BAD_REQUEST", "Speech not sorted yet stays in My notes");
  }
  return note;
}

// MARK: - Claims

/** Links an unlinked person in a note to the viewer, or undoes their own claim. */
export async function setClaim(
  userId: string,
  noteId: string,
  handle: string,
  claimed: boolean,
) {
  if (!(await canRead(userId, noteId))) fail("NOT_FOUND", "No such note");
  const [person] = await db
    .select()
    .from(notePeople)
    .where(and(eq(notePeople.noteId, noteId), eq(notePeople.handle, handle)));
  if (!person || person.isOwner) fail("NOT_FOUND", "No such person");
  if (claimed) {
    if (person.memberId) fail("CONFLICT", "Already linked");
    const [mine] = await db
      .select({ handle: notePeople.handle })
      .from(notePeople)
      .where(
        and(eq(notePeople.noteId, noteId), eq(notePeople.memberId, userId)),
      );
    if (mine) fail("CONFLICT", "You're already in this note");
    await db
      .update(notePeople)
      .set({ memberId: userId, linkedBy: "claim", linkedAt: new Date() })
      .where(and(eq(notePeople.noteId, noteId), eq(notePeople.handle, handle)));
  } else {
    if (person.memberId !== userId || person.linkedBy !== "claim") {
      fail("FORBIDDEN");
    }
    await db
      .update(notePeople)
      .set({ memberId: null, linkedBy: null, linkedAt: null })
      .where(and(eq(notePeople.noteId, noteId), eq(notePeople.handle, handle)));
  }
}

/** People others claimed in someone's notes, so their Mac can link those voices too. */
export async function claimsFor(ownerId: string) {
  return db
    .select({
      sourceKey: notes.sourceKey,
      handle: notePeople.handle,
      memberId: notePeople.memberId,
      linkedAt: notePeople.linkedAt,
    })
    .from(notePeople)
    .innerJoin(notes, eq(notes.id, notePeople.noteId))
    .where(and(eq(notes.ownerId, ownerId), eq(notePeople.linkedBy, "claim")));
}

// MARK: - Share links

export function newToken() {
  return randomBytes(18).toString("base64url");
}

/**
 * The live link with this access to one note, or to a whole call's notes
 * in the order given, made if there isn't one.
 */
export async function linkFor(
  userId: string,
  noteIds: string | string[],
  access: LinkAccess,
  transcript = true,
) {
  const ids = [...new Set(typeof noteIds === "string" ? [noteIds] : noteIds)];
  if (ids.length === 0) fail("BAD_REQUEST", "No notes to link to");
  for (const noteId of ids) {
    const note = await requireShareableNote(userId, noteId);
    if (access === "space" && !note.spaceId) {
      fail(
        "BAD_REQUEST",
        ids.length > 1
          ? "Every note of the call has to be in a space"
          : "This note isn't in a space",
      );
    }
  }
  const candidates = await db
    .select({ id: shareLinks.id })
    .from(shareLinks)
    .where(
      and(
        eq(shareLinks.noteId, ids[0]!),
        eq(shareLinks.access, access),
        eq(shareLinks.transcript, transcript),
        isNull(shareLinks.revokedAt),
      ),
    );
  for (const candidate of candidates) {
    const theirs = await linkNoteIds(candidate.id, ids[0]!);
    if (theirs.join(" ") === ids.join(" ")) return candidate.id;
  }
  const id = newToken();
  // Together, so no one asks for a link to the first note alone and is given
  // this one before its other notes are on it.
  await db.transaction(async (tx) => {
    await tx
      .insert(shareLinks)
      .values({ id, noteId: ids[0]!, access, transcript, createdById: userId });
    if (ids.length > 1) {
      await tx
        .insert(shareLinkNotes)
        .values(
          ids.map((noteId, position) => ({ linkId: id, noteId, position })),
        );
    }
  });
  return id;
}

/** The notes a link shows, in order: its call's notes, or its one note. */
async function linkNoteIds(linkId: string, noteId: string) {
  const rows = await db
    .select({ noteId: shareLinkNotes.noteId })
    .from(shareLinkNotes)
    .where(eq(shareLinkNotes.linkId, linkId))
    .orderBy(asc(shareLinkNotes.position));
  return rows.length > 0 ? rows.map((r) => r.noteId) : [noteId];
}

/** Links to a note: its own, and those of calls it's part of. */
export async function linksOf(noteId: string) {
  const calls = await db
    .select({ linkId: shareLinkNotes.linkId })
    .from(shareLinkNotes)
    .where(eq(shareLinkNotes.noteId, noteId));
  const ids = calls.map((c) => c.linkId);
  const links = await db
    .select({
      id: shareLinks.id,
      access: shareLinks.access,
      transcript: shareLinks.transcript,
      createdAt: shareLinks.createdAt,
      revokedAt: shareLinks.revokedAt,
    })
    .from(shareLinks)
    .where(
      ids.length > 0
        ? or(eq(shareLinks.noteId, noteId), inArray(shareLinks.id, ids))
        : eq(shareLinks.noteId, noteId),
    )
    .orderBy(desc(shareLinks.createdAt));
  const counts = new Map<string, number>();
  if (ids.length > 0) {
    const rows = await db
      .select({ linkId: shareLinkNotes.linkId, notes: count() })
      .from(shareLinkNotes)
      .where(inArray(shareLinkNotes.linkId, ids))
      .groupBy(shareLinkNotes.linkId);
    for (const row of rows) counts.set(row.linkId, row.notes);
  }
  return links.map((link) => ({ ...link, notes: counts.get(link.id) ?? 1 }));
}

/** Whether a link shows this note. */
export async function linkShows(linkId: string, noteId: string) {
  const [link] = await db
    .select({ noteId: shareLinks.noteId })
    .from(shareLinks)
    .where(eq(shareLinks.id, linkId));
  if (!link) return false;
  return (await linkNoteIds(linkId, link.noteId)).includes(noteId);
}

/**
 * What a link opens. `needsSignIn` when the link is for people signed in and
 * nobody is, `denied` when the viewer can't see where the note is filed.
 */
export async function openLink(token: string, userId: string | null) {
  const [link] = await db
    .select()
    .from(shareLinks)
    .where(and(eq(shareLinks.id, token), isNull(shareLinks.revokedAt)));
  if (!link) return { state: "missing" as const };
  if (link.access !== "public" && !userId)
    return { state: "needsSignIn" as const };
  // A link for people in the space shows the notes the viewer can read.
  const ids = [];
  for (const noteId of await linkNoteIds(link.id, link.noteId)) {
    if (link.access !== "space" || (await canRead(userId, noteId))) {
      ids.push(noteId);
    }
  }
  if (ids.length === 0) return { state: "denied" as const };
  const found = [];
  for (const noteId of ids) {
    const note = await noteDetail(noteId);
    if (note) found.push(link.transcript ? note : { ...note, transcript: [] });
  }
  if (found.length === 0) return { state: "missing" as const };
  return {
    state: "open" as const,
    note: found[0]!,
    /** More than one for a call's link. */
    notes: found,
    access: link.access,
  };
}

/**
 * What a link's preview card shows to anyone, signed in or not: the title,
 * when and who, and the note itself only when the link is public.
 */
export async function linkPreview(token: string) {
  const [link] = await db
    .select({ noteId: shareLinks.noteId, access: shareLinks.access })
    .from(shareLinks)
    .where(and(eq(shareLinks.id, token), isNull(shareLinks.revokedAt)));
  if (!link) return null;
  const found = [];
  for (const noteId of await linkNoteIds(token, link.noteId)) {
    const note = await noteDetail(noteId);
    if (note) found.push(note);
  }
  const note = found[0];
  if (!note) return null;
  if (found.length === 1) {
    return {
      access: link.access,
      title: note.title,
      body: link.access === "public" ? note.body : null,
      startedAt: note.startedAt,
      durationSeconds: note.durationSeconds,
      ownerName: note.ownerName,
      people: note.people,
      notes: 1,
    };
  }
  const last = found[found.length - 1]!;
  const end = last.startedAt.getTime() + last.durationSeconds * 1000;
  return {
    access: link.access,
    title: callTitle(found),
    body:
      link.access === "public"
        ? found.map((n) => `## ${n.title}\n\n${n.body}`).join("\n\n")
        : null,
    startedAt: note.startedAt,
    durationSeconds: Math.round((end - note.startedAt.getTime()) / 1000),
    ownerName: note.ownerName,
    people: mergePeople(found),
    notes: found.length,
  };
}

/** A call's notes' people, each once. Handles are the same across one Mac's notes. */
export function mergePeople(found: NoteDetail[]) {
  const people = new Map<string, NoteDetail["people"][number]>();
  for (const note of found) {
    for (const person of note.people) {
      if (!people.has(person.handle)) people.set(person.handle, person);
    }
  }
  return [...people.values()];
}

/** "Call with Jeffrey and Sam", from who was on it besides the owner. */
export function callTitle(found: NoteDetail[]) {
  const names = mergePeople(found)
    .filter((p) => !p.isOwner)
    .map((p) => firstName(p.name));
  if (names.length === 0) return "Call";
  if (names.length === 1) return `Call with ${names[0]}`;
  return `Call with ${names.slice(0, -1).join(", ")} and ${names[names.length - 1]}`;
}
