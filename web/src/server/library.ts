import "server-only";

import { randomBytes } from "node:crypto";
import { TRPCError } from "@trpc/server";
import { and, asc, desc, eq, inArray, isNull, or, type SQL } from "drizzle-orm";
import { z } from "zod";

import { db } from "~/server/db";
import {
  folders,
  type LinkAccess,
  notePeople,
  notes,
  shareLinks,
  spaceInvites,
  spaceMembers,
  spaces,
  type SpaceRole,
  users,
} from "~/server/db/schema";

// Everything the website and the Mac app read and change, with the access
// rules in one place. A space is visible only to its members. Every note is
// in its owner's My notes, and is also visible to its space's members when
// it's in a space, or to anyone with a share link.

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
};

export type SpaceSummary = {
  id: string;
  name: string;
  role: SpaceRole;
  folders: FolderNode[];
};

/** The spaces someone is in, with every folder, sorted by name. */
export async function spacesFor(userId: string): Promise<SpaceSummary[]> {
  const rows = await db
    .select({ id: spaces.id, name: spaces.name, role: spaceMembers.role })
    .from(spaceMembers)
    .innerJoin(spaces, eq(spaces.id, spaceMembers.spaceId))
    .where(eq(spaceMembers.userId, userId))
    .orderBy(asc(spaces.name));
  if (rows.length === 0) return [];
  const folderRows = await db
    .select({
      id: folders.id,
      name: folders.name,
      parentId: folders.parentId,
      spaceId: folders.spaceId,
    })
    .from(folders)
    .where(
      inArray(
        folders.spaceId,
        rows.map((r) => r.id),
      ),
    )
    .orderBy(asc(folders.name));
  return rows.map((space) => ({
    ...space,
    folders: folderRows
      .filter((f) => f.spaceId === space.id)
      .map(({ id, name, parentId }) => ({ id, name, parentId })),
  }));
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
  people: string[];
};

/** Notes in a space, newest first. `folderId` undefined means every folder. */
export async function notesIn(spaceId: string, folderId?: string | null) {
  const where =
    folderId === undefined
      ? eq(notes.spaceId, spaceId)
      : and(
          eq(notes.spaceId, spaceId),
          folderId === null
            ? isNull(notes.folderId)
            : eq(notes.folderId, folderId),
        );
  return listNotes(where);
}

/** Someone's own notes, wherever they are. */
export async function myNotes(userId: string) {
  return listNotes(eq(notes.ownerId, userId));
}

/** The newest of someone's own notes and the notes in their spaces. */
export async function recentNotes(userId: string, limit = 50) {
  const spaceIds = (await spacesFor(userId)).map((s) => s.id);
  const mine = eq(notes.ownerId, userId);
  return listNotes(
    spaceIds.length > 0 ? or(mine, inArray(notes.spaceId, spaceIds)) : mine,
    limit,
  );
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
    })
    .from(notes)
    .innerJoin(users, eq(users.id, notes.ownerId))
    .where(where)
    .orderBy(desc(notes.startedAt))
    .limit(limit);
  if (rows.length === 0) return [];
  const people = await peopleOf(rows.map((r) => r.id));
  return rows.map((row) => ({
    ...row,
    people: people
      .filter((p) => p.noteId === row.id && p.handle.startsWith("S"))
      .map((p) => p.name),
  }));
}

export type Person = {
  noteId: string;
  handle: string;
  /** The account's name when linked, otherwise the owner's label. */
  name: string;
  label: string;
  isOwner: boolean;
  memberId: string | null;
  memberImage: string | null;
  linkedBy: "owner" | "claim" | null;
};

async function peopleOf(noteIds: string[]): Promise<Person[]> {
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
    .where(inArray(notePeople.noteId, noteIds));
  return rows.map((r) => ({
    noteId: r.noteId,
    handle: r.handle,
    name: r.memberName ?? r.label,
    label: r.label,
    isOwner: r.isOwner,
    memberId: r.memberId,
    memberImage: r.memberImage,
    linkedBy: r.linkedBy ?? null,
  }));
}

export async function canRead(userId: string | null, noteId: string) {
  const [note] = await db
    .select({ ownerId: notes.ownerId, spaceId: notes.spaceId })
    .from(notes)
    .where(eq(notes.id, noteId));
  if (!note || !userId) return false;
  if (note.ownerId === userId) return true;
  return note.spaceId !== null && (await roleIn(userId, note.spaceId)) !== null;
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
  };
}

export type NoteDetail = NonNullable<Awaited<ReturnType<typeof noteDetail>>>;

/** From the top folder down to this one. */
export async function folderPath(folderId: string) {
  const path: FolderNode[] = [];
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

export async function requireFolderIn(spaceId: string, folderId: string) {
  const [folder] = await db
    .select({ id: folders.id })
    .from(folders)
    .where(and(eq(folders.id, folderId), eq(folders.spaceId, spaceId)));
  if (!folder) fail("NOT_FOUND", "No such folder");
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

/** Adds or replaces a note from the Mac. */
export async function publish(ownerId: string, input: PublishInput) {
  if (input.spaceId) {
    await requireRole(ownerId, input.spaceId);
    if (input.folderId) await requireFolderIn(input.spaceId, input.folderId);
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
  await db.delete(shareLinks).where(inArray(shareLinks.noteId, noteIds));
  await db.delete(notes).where(inArray(notes.id, noteIds));
}

/** Deletes a space. Its notes go back to their owners' My notes. */
export async function deleteSpace(spaceId: string) {
  await db
    .update(notes)
    .set({ spaceId: null, folderId: null })
    .where(eq(notes.spaceId, spaceId));
  await db.delete(folders).where(eq(folders.spaceId, spaceId));
  await db.delete(spaceInvites).where(eq(spaceInvites.spaceId, spaceId));
  await db.delete(spaceMembers).where(eq(spaceMembers.spaceId, spaceId));
  await db.delete(spaces).where(eq(spaces.id, spaceId));
}

export async function requireOwnNote(userId: string, noteId: string) {
  const [note] = await db
    .select({ ownerId: notes.ownerId, spaceId: notes.spaceId })
    .from(notes)
    .where(eq(notes.id, noteId));
  if (note?.ownerId !== userId) fail("NOT_FOUND", "No such note");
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

/** The note's live link with this access, made if there isn't one. */
export async function linkFor(
  userId: string,
  noteId: string,
  access: LinkAccess,
) {
  const note = await requireOwnNote(userId, noteId);
  if (access === "space" && !note.spaceId) {
    fail("BAD_REQUEST", "This note isn't in a space");
  }
  const [existing] = await db
    .select({ id: shareLinks.id })
    .from(shareLinks)
    .where(
      and(
        eq(shareLinks.noteId, noteId),
        eq(shareLinks.access, access),
        isNull(shareLinks.revokedAt),
      ),
    );
  if (existing) return existing.id;
  const id = newToken();
  await db
    .insert(shareLinks)
    .values({ id, noteId, access, createdById: userId });
  return id;
}

/**
 * What a link opens. `needsSignIn` when the link is for people signed in and
 * nobody is, `denied` when the viewer isn't in the note's space.
 */
export async function openLink(token: string, userId: string | null) {
  const [link] = await db
    .select()
    .from(shareLinks)
    .where(and(eq(shareLinks.id, token), isNull(shareLinks.revokedAt)));
  if (!link) return { state: "missing" as const };
  if (link.access !== "public" && !userId)
    return { state: "needsSignIn" as const };
  if (link.access === "space" && !(await canRead(userId, link.noteId))) {
    return { state: "denied" as const };
  }
  const note = await noteDetail(link.noteId);
  if (!note) return { state: "missing" as const };
  return { state: "open" as const, note, access: link.access };
}
