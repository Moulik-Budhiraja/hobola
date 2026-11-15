import { and, count, desc, eq } from "drizzle-orm";
import { z } from "zod";

import { createTRPCRouter, protectedProcedure } from "~/server/api/trpc";
import { notes, shareLinks } from "~/server/db/schema";
import {
  canRead,
  fail,
  linkFor,
  myNotes,
  noteDetail,
  notesIn,
  recentNotes,
  requireFolderVisible,
  requireOwnNote,
  requireRole,
  requireShareableNote,
  setClaim,
} from "~/server/library";
import { searchNotes } from "~/server/search";

/** Which notes a list shows. */
const scope = z.discriminatedUnion("kind", [
  z.object({ kind: z.literal("recent") }),
  z.object({ kind: z.literal("mine") }),
  z.object({
    kind: z.literal("folder"),
    spaceId: z.string(),
    folderId: z.string().nullable(),
  }),
]);

export type NoteScope = z.infer<typeof scope>;

export const notesRouter = createTRPCRouter({
  list: protectedProcedure.input(scope).query(({ ctx, input }) => {
    const userId = ctx.session.user.id;
    if (input.kind === "recent") return recentNotes(userId);
    if (input.kind === "mine") return myNotes(userId);
    return notesIn(userId, input.spaceId, input.folderId);
  }),

  /**
   * Notes the viewer can see that match, and the lines said in them that do.
   * The iPhone calls this too.
   */
  search: protectedProcedure
    .input(z.object({ query: z.string() }))
    .query(({ ctx, input }) => searchNotes(ctx.session.user.id, input.query)),

  /** How many notes are in the viewer's My notes. */
  count: protectedProcedure.query(async ({ ctx }) => {
    const [row] = await ctx.db
      .select({ count: count() })
      .from(notes)
      .where(eq(notes.ownerId, ctx.session.user.id));
    return row?.count ?? 0;
  }),

  get: protectedProcedure
    .input(z.object({ id: z.string() }))
    .query(async ({ ctx, input }) => {
      if (!(await canRead(ctx.session.user.id, input.id))) {
        fail("NOT_FOUND", "No such note");
      }
      return (await noteDetail(input.id))!;
    }),

  /**
   * The owner moves a note to a folder or space they're in, or back to only
   * their My notes with a null space.
   */
  move: protectedProcedure
    .input(
      z.object({
        id: z.string(),
        spaceId: z.string().nullable(),
        folderId: z.string().nullable(),
      }),
    )
    .mutation(async ({ ctx, input }) => {
      await requireShareableNote(ctx.session.user.id, input.id);
      if (input.spaceId) {
        await requireRole(ctx.session.user.id, input.spaceId);
        if (input.folderId) {
          await requireFolderVisible(
            ctx.session.user.id,
            input.spaceId,
            input.folderId,
          );
        }
      }
      await ctx.db
        .update(notes)
        .set({
          spaceId: input.spaceId,
          folderId: input.spaceId ? input.folderId : null,
        })
        .where(eq(notes.id, input.id));
    }),

  claim: protectedProcedure
    .input(
      z.object({ id: z.string(), handle: z.string(), claimed: z.boolean() }),
    )
    .mutation(({ ctx, input }) =>
      setClaim(ctx.session.user.id, input.id, input.handle, input.claimed),
    ),

  links: protectedProcedure
    .input(z.object({ id: z.string() }))
    .query(async ({ ctx, input }) => {
      await requireOwnNote(ctx.session.user.id, input.id);
      return ctx.db
        .select({
          id: shareLinks.id,
          access: shareLinks.access,
          transcript: shareLinks.transcript,
          createdAt: shareLinks.createdAt,
          revokedAt: shareLinks.revokedAt,
        })
        .from(shareLinks)
        .where(eq(shareLinks.noteId, input.id))
        .orderBy(desc(shareLinks.createdAt));
    }),

  createLink: protectedProcedure
    .input(
      z.object({
        id: z.string(),
        access: z.enum(["public", "signedIn", "space"]),
        transcript: z.boolean(),
      }),
    )
    .mutation(async ({ ctx, input }) => ({
      token: await linkFor(
        ctx.session.user.id,
        input.id,
        input.access,
        input.transcript,
      ),
    })),

  revokeLink: protectedProcedure
    .input(z.object({ id: z.string(), token: z.string() }))
    .mutation(async ({ ctx, input }) => {
      await requireOwnNote(ctx.session.user.id, input.id);
      await ctx.db
        .update(shareLinks)
        .set({ revokedAt: new Date() })
        .where(
          and(eq(shareLinks.id, input.token), eq(shareLinks.noteId, input.id)),
        );
    }),
});
