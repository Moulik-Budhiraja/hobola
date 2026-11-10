import { and, desc, eq, isNull } from "drizzle-orm";
import { z } from "zod";

import { createTRPCRouter, protectedProcedure } from "~/server/api/trpc";
import { resetBeaconKey } from "~/server/beacon";
import { devices } from "~/server/db/schema";
import { setHomeMac } from "~/server/recordings";

export const devicesRouter = createTRPCRouter({
  list: protectedProcedure.query(({ ctx }) =>
    ctx.db
      .select({
        id: devices.id,
        name: devices.name,
        kind: devices.kind,
        home: devices.home,
        createdAt: devices.createdAt,
        lastUsedAt: devices.lastUsedAt,
      })
      .from(devices)
      .where(
        and(eq(devices.userId, ctx.session.user.id), isNull(devices.revokedAt)),
      )
      .orderBy(desc(devices.createdAt)),
  ),

  /** The Mac that transcribes what this person's phone records. */
  setHome: protectedProcedure
    .input(z.object({ id: z.string() }))
    .mutation(({ ctx, input }) => setHomeMac(ctx.session.user.id, input.id)),

  /** A disconnected home Mac stops being home. The next Mac to check in takes over. */
  revoke: protectedProcedure
    .input(z.object({ id: z.string() }))
    .mutation(async ({ ctx, input }) => {
      await ctx.db
        .update(devices)
        .set({ revokedAt: new Date(), home: false })
        .where(
          and(
            eq(devices.id, input.id),
            eq(devices.userId, ctx.session.user.id),
          ),
        );
      await resetBeaconKey(ctx.session.user.id);
    }),
});
