import { z } from "zod";

import { createTRPCRouter, protectedProcedure } from "~/server/api/trpc";
import { connectorsOf, revokeConnector } from "~/server/oauth";

/** AI apps connected through /mcp, which only the website manages. */
export const connectorsRouter = createTRPCRouter({
  list: protectedProcedure.query(({ ctx }) =>
    connectorsOf(ctx.session.user.id),
  ),

  revoke: protectedProcedure
    .input(z.object({ id: z.string() }))
    .mutation(({ ctx, input }) =>
      revokeConnector(input.id, ctx.session.user.id),
    ),
});
