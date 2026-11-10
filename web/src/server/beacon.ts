import "server-only";

import { randomBytes } from "node:crypto";
import { and, eq, isNull } from "drizzle-orm";

import { db } from "~/server/db";
import { users } from "~/server/db/schema";

// A Mac that's listening says so over Bluetooth, and the owner's iPhone
// nearby stops keeping the same audio. What the Mac says is made from this
// key and the time, so only that person's devices can say it or recognise
// it, and a copy of it stops working within a minute or so. The key never
// leaves the account's own devices.

/** The account's beacon key, 32 random bytes in base64, made on first use. */
export async function beaconKey(userId: string) {
  // Only fills an empty one, so two devices asking at once get the same key.
  await db
    .update(users)
    .set({ beaconKey: randomBytes(32).toString("base64") })
    .where(and(eq(users.id, userId), isNull(users.beaconKey)));
  const [row] = await db
    .select({ key: users.beaconKey })
    .from(users)
    .where(eq(users.id, userId));
  return row?.key ?? null;
}

/**
 * Throws the key away, so a device that has signed out can't use the one it
 * knew. The devices still signed in pick up the new one when they next ask.
 */
export async function resetBeaconKey(userId: string) {
  await db.update(users).set({ beaconKey: null }).where(eq(users.id, userId));
}
