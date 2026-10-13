import { macRoute } from "~/server/mac";
import { members, spacesFor } from "~/server/library";

/** Who is signed in, their spaces and folders, and everyone they can link people to. */
export const GET = macRoute(async (user) => ({
  user,
  spaces: await spacesFor(user.id),
  members: await members(),
}));
