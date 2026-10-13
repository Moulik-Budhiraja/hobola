import { and, desc, eq, isNull } from "drizzle-orm";
import { z } from "zod";

import { createTRPCRouter, protectedProcedure } from "~/server/api/trpc";
import { devices } from "~/server/db/schema";

export const devicesRouter = createTRPCRouter({
  list: protectedProcedure.query(({ ctx }) =>
    ctx.db
      .select({
        id: devices.id,
        name: devices.name,
        createdAt: devices.createdAt,
        lastUsedAt: devices.lastUsedAt,
      })
      .from(devices)
      .where(
        and(eq(devices.userId, ctx.session.user.id), isNull(devices.revokedAt)),
      )
      .orderBy(desc(devices.createdAt)),
  ),

  revoke: protectedProcedure
    .input(z.object({ id: z.string() }))
    .mutation(async ({ ctx, input }) => {
      await ctx.db
        .update(devices)
        .set({ revokedAt: new Date() })
        .where(
          and(
            eq(devices.id, input.id),
            eq(devices.userId, ctx.session.user.id),
          ),
        );
    }),
});
