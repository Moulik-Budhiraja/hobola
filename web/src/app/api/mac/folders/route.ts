import { z } from "zod";

import { createFolder } from "~/server/library";
import { macRoute } from "~/server/mac";

const input = z.object({
  spaceId: z.string(),
  parentId: z.string().nullable(),
  name: z.string().trim().min(1).max(120),
});

/** A new folder, for moving a note into from the Mac. */
export const POST = macRoute(async (user, request) =>
  createFolder(user.id, input.parse(await request.json())),
);
