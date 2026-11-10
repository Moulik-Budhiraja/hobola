import "server-only";

import { randomUUID } from "node:crypto";
import { createWriteStream } from "node:fs";
import { mkdir, readFile, rename, rm, stat } from "node:fs/promises";
import path from "node:path";
import { Readable, Transform } from "node:stream";
import { pipeline } from "node:stream/promises";
import type { ReadableStream as WebReadableStream } from "node:stream/web";
import { and, asc, desc, eq, gt, isNull, lt, ne, or } from "drizzle-orm";
import { z } from "zod";

import { db } from "~/server/db";
import { devices, recordings } from "~/server/db/schema";
import { fail } from "~/server/library";
import { type MacUser } from "~/server/mac";

// The holding zone. A phone uploads what it records, the owner's home Mac
// downloads and transcribes it, and the audio is deleted here as soon as the
// Mac says it's done. Only the account that recorded it can reach it.

/** Next to the database unless `HOLDING_DIR` says otherwise. */
function holdingDir() {
  if (process.env.HOLDING_DIR) return process.env.HOLDING_DIR;
  const url = process.env.DATABASE_URL ?? "file:./db.sqlite";
  const file = url.replace(/^file:/, "");
  return path.join(path.dirname(path.resolve(file)), "holding");
}

const fileOf = (id: string) => path.join(holdingDir(), `${id}.m4a`);

/** About 14 hours at the phone's bitrate. */
const maxBytes = 200_000_000;

/** A Mac that took a recording and went quiet for this long loses it to the home Mac. */
const claimTimeout = 60 * 60 * 1000;

// MARK: - The home Mac

/** The Mac that transcribes this person's phone recordings, if they have one. */
export async function homeMac(userId: string) {
  const [row] = await db
    .select({ id: devices.id, name: devices.name })
    .from(devices)
    .where(
      and(
        eq(devices.userId, userId),
        eq(devices.kind, "mac"),
        eq(devices.home, true),
        isNull(devices.revokedAt),
      ),
    );
  return row ?? null;
}

/** Makes one of this person's Macs their home Mac, and no other. */
export async function setHomeMac(userId: string, deviceId: string) {
  const [device] = await db
    .select({ kind: devices.kind })
    .from(devices)
    .where(
      and(
        eq(devices.id, deviceId),
        eq(devices.userId, userId),
        isNull(devices.revokedAt),
      ),
    );
  if (device?.kind !== "mac") fail("NOT_FOUND", "No such Mac");
  await db.transaction(async (tx) => {
    await tx
      .update(devices)
      .set({ home: false })
      .where(and(eq(devices.userId, userId), ne(devices.id, deviceId)));
    await tx
      .update(devices)
      .set({ home: true })
      .where(eq(devices.id, deviceId));
  });
}

/** A Mac asking for recordings becomes the home Mac when there isn't one. */
async function isHome(user: MacUser) {
  if (user.device.kind !== "mac") return false;
  if (user.device.home) return true;
  if (await homeMac(user.id)) return false;
  await setHomeMac(user.id, user.device.id);
  return true;
}

// MARK: - Phones

export const uploadInput = z.object({
  id: z.string().uuid(),
  startedAt: z.coerce.number().int().positive(),
  durationSeconds: z.coerce
    .number()
    .min(0)
    .max(24 * 60 * 60),
});

/**
 * Saves a phone's recording. Uploading the same ID again replaces the file,
 * unless a Mac already has it.
 */
export async function saveUpload(
  user: MacUser,
  input: z.infer<typeof uploadInput>,
  body: ReadableStream<Uint8Array> | null,
) {
  if (user.device.kind !== "phone") fail("FORBIDDEN", "Only phones upload");
  if (!body) fail("BAD_REQUEST", "No audio");
  const [existing] = await db
    .select({ userId: recordings.userId, claimedAt: recordings.claimedAt })
    .from(recordings)
    .where(eq(recordings.id, input.id));
  if (existing && existing.userId !== user.id) fail("CONFLICT");
  if (existing?.claimedAt) return { id: input.id };

  await mkdir(holdingDir(), { recursive: true });
  // A phone that gave up on an upload starts it again, and the two can
  // overlap here, so each writes its own file.
  const partial = `${fileOf(input.id)}.${randomUUID()}.part`;
  let bytes = 0;
  const counter = new Transform({
    transform(chunk: Buffer, _encoding, done) {
      bytes += chunk.length;
      if (bytes > maxBytes) done(new Error("Too large"));
      else done(null, chunk);
    },
  });
  try {
    await pipeline(
      Readable.fromWeb(body as WebReadableStream<Uint8Array>),
      counter,
      createWriteStream(partial),
    );
  } catch (error) {
    await rm(partial, { force: true });
    if (bytes > maxBytes) fail("PAYLOAD_TOO_LARGE", "Recording too large");
    throw error;
  }
  if (bytes === 0) {
    await rm(partial, { force: true });
    fail("BAD_REQUEST", "No audio");
  }
  await rename(partial, fileOf(input.id));

  const values = {
    startedAt: new Date(input.startedAt),
    durationSeconds: input.durationSeconds,
    bytes,
    uploadedAt: new Date(),
  };
  await db
    .insert(recordings)
    .values({
      id: input.id,
      userId: user.id,
      deviceId: user.device.id,
      ...values,
    })
    .onConflictDoUpdate({ target: recordings.id, set: values });
  return { id: input.id };
}

/**
 * What happened to this person's recent recordings, for the phone: waiting
 * for the home Mac, being transcribed, or done.
 */
export async function recordingStatus(userId: string) {
  const since = new Date(Date.now() - 7 * 24 * 60 * 60 * 1000);
  const rows = await db
    .select({
      id: recordings.id,
      startedAt: recordings.startedAt,
      durationSeconds: recordings.durationSeconds,
      uploadedAt: recordings.uploadedAt,
      claimedAt: recordings.claimedAt,
      processedAt: recordings.processedAt,
    })
    .from(recordings)
    .where(
      and(
        eq(recordings.userId, userId),
        or(isNull(recordings.processedAt), gt(recordings.processedAt, since)),
      ),
    )
    .orderBy(desc(recordings.startedAt));
  return { homeMac: await homeMac(userId), recordings: rows };
}

/** Throws away a recording the home Mac hasn't finished. */
export async function discard(userId: string, id: string) {
  const [row] = await db
    .select({ processedAt: recordings.processedAt })
    .from(recordings)
    .where(and(eq(recordings.id, id), eq(recordings.userId, userId)));
  if (!row) return;
  await rm(fileOf(id), { force: true });
  await db.delete(recordings).where(eq(recordings.id, id));
}

// MARK: - The home Mac

/**
 * Recordings waiting for this Mac, oldest first. Empty unless it's the home
 * Mac. One another Mac took and never finished comes back after an hour.
 */
export async function inbox(user: MacUser) {
  const home = await isHome(user);
  const mac = await homeMac(user.id);
  if (!home) return { home, homeMac: mac, recordings: [] };
  const stale = new Date(Date.now() - claimTimeout);
  const rows = await db
    .select({
      id: recordings.id,
      startedAt: recordings.startedAt,
      durationSeconds: recordings.durationSeconds,
      bytes: recordings.bytes,
    })
    .from(recordings)
    .where(
      and(
        eq(recordings.userId, user.id),
        isNull(recordings.processedAt),
        or(
          isNull(recordings.claimedBy),
          eq(recordings.claimedBy, user.device.id),
          lt(recordings.claimedAt, stale),
        ),
      ),
    )
    .orderBy(asc(recordings.startedAt));
  return { home, homeMac: mac, recordings: rows };
}

async function ownRecording(user: MacUser, id: string) {
  const [row] = await db
    .select()
    .from(recordings)
    .where(and(eq(recordings.id, id), eq(recordings.userId, user.id)));
  if (!row || row.processedAt) fail("NOT_FOUND", "No such recording");
  return row;
}

/** The audio, for a Mac of the same account. Marks it as taken by that Mac. */
export async function download(user: MacUser, id: string) {
  if (user.device.kind !== "mac") fail("FORBIDDEN");
  await ownRecording(user, id);
  const file = fileOf(id);
  const size = await stat(file).catch(() => null);
  if (!size) fail("NOT_FOUND", "No such recording");
  await db
    .update(recordings)
    .set({ claimedAt: new Date(), claimedBy: user.device.id })
    .where(eq(recordings.id, id));
  return new Response(new Uint8Array(await readFile(file)), {
    headers: {
      "Content-Type": "audio/mp4",
      "Content-Length": String(size.size),
    },
  });
}

/** The Mac has transcribed it and kept the audio, so it goes from here. */
export async function finish(user: MacUser, id: string) {
  if (user.device.kind !== "mac") fail("FORBIDDEN");
  const [row] = await db
    .select({ processedAt: recordings.processedAt })
    .from(recordings)
    .where(and(eq(recordings.id, id), eq(recordings.userId, user.id)));
  if (!row) fail("NOT_FOUND", "No such recording");
  if (row.processedAt) return;
  await rm(fileOf(id), { force: true });
  await db
    .update(recordings)
    .set({ processedAt: new Date(), claimedBy: user.device.id })
    .where(eq(recordings.id, id));
}
