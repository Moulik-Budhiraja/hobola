import { fail } from "~/server/library";
import { macRoute } from "~/server/mac";
import { setHomeMac } from "~/server/recordings";

/** Makes the Mac calling this the one that transcribes phone recordings. */
export const POST = macRoute(async (user) => {
  if (user.device.kind !== "mac") fail("FORBIDDEN");
  await setHomeMac(user.id, user.device.id);
});
