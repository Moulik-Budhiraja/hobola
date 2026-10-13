import { eq } from "drizzle-orm";

import { db } from "~/server/db";
import { notes } from "~/server/db/schema";
import { publish, publishInput, unpublish } from "~/server/library";
import { macRoute } from "~/server/mac";

/** This person's published notes, so the Mac knows what is still up. */
export const GET = macRoute(async (user) =>
  db
    .select({
      id: notes.id,
      sourceKey: notes.sourceKey,
      spaceId: notes.spaceId,
      folderId: notes.folderId,
    })
    .from(notes)
    .where(eq(notes.ownerId, user.id)),
);

/** Publishes a note, or replaces the copy published before. */
export const PUT = macRoute(async (user, request) => {
  const input = publishInput.parse(await request.json());
  return { id: await publish(user.id, input) };
});

export const DELETE = macRoute(async (user, request) => {
  const sourceKey = new URL(request.url).searchParams.get("sourceKey");
  if (sourceKey) await unpublish(user.id, sourceKey);
});
