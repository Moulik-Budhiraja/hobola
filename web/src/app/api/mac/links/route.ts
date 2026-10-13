import { z } from "zod";

import { linkFor } from "~/server/library";
import { macRoute } from "~/server/mac";
import { siteURL } from "~/server/site";

const input = z.object({
  noteId: z.string(),
  access: z.enum(["public", "signedIn", "space"]),
  transcript: z.boolean().default(true),
});

/** The note's link with this access, made if needed. */
export const POST = macRoute(async (user, request) => {
  const { noteId, access, transcript } = input.parse(await request.json());
  const token = await linkFor(user.id, noteId, access, transcript);
  return { url: siteURL(`/s/${token}`, request) };
});
