import { and, eq, isNull } from "drizzle-orm";

import { resetBeaconKey } from "~/server/beacon";
import { db } from "~/server/db";
import { devices } from "~/server/db/schema";
import { macRoute, tokenHash } from "~/server/mac";

/** Signs this Mac or iPhone out by revoking its token. */
export const POST = macRoute(async (user, request) => {
  const token = request.headers.get("authorization")?.slice(7).trim() ?? "";
  await db
    .update(devices)
    .set({ revokedAt: new Date(), home: false })
    .where(
      and(
        eq(devices.userId, user.id),
        eq(devices.tokenHash, tokenHash(token)),
        isNull(devices.revokedAt),
      ),
    );
  await resetBeaconKey(user.id);
});
