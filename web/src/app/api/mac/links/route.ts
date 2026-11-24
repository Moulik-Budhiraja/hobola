import { z } from "zod";

import { linkFor } from "~/server/library";
import { macRoute } from "~/server/mac";
import { siteURL } from "~/server/site";

/** One note, or every note of a call in order with `noteIds`. */
const input = z
  .object({
    noteId: z.string().optional(),
    noteIds: z.array(z.string()).min(1).max(50).optional(),
    access: z.enum(["public", "signedIn", "space"]),
    transcript: z.boolean().default(true),
  })
  .refine((body) => body.noteId ?? body.noteIds, "noteId or noteIds is needed");

/** The link with this access, made if needed. */
export const POST = macRoute(async (user, request) => {
  const { noteId, noteIds, access, transcript } = input.parse(
    await request.json(),
  );
  const token = await linkFor(user.id, noteIds ?? noteId!, access, transcript);
  return { url: siteURL(`/s/${token}`, request) };
});
