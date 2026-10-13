import { z } from "zod";

import { notesForCopy, noteVersions } from "~/server/library";
import { macRoute } from "~/server/mac";

/** Every note this person can see, with versions, for the Mac's copy. */
export const GET = macRoute(async (user) => ({
  notes: await noteVersions(user.id),
}));

/** The full notes whose versions changed. */
export const POST = macRoute(async (user, request) => {
  const { ids } = z
    .object({ ids: z.array(z.string()).max(100) })
    .parse(await request.json());
  return notesForCopy(user.id, ids);
});
