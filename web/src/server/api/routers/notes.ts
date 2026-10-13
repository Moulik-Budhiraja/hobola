import { and, desc, eq } from "drizzle-orm";
import { z } from "zod";

import { createTRPCRouter, protectedProcedure } from "~/server/api/trpc";
import { notes, shareLinks } from "~/server/db/schema";
import {
  canRead,
  deleteNotes,
  fail,
  linkFor,
  noteDetail,
  requireFolderIn,
  requireOwnNote,
  requireRole,
  setClaim,
} from "~/server/library";

export const notesRouter = createTRPCRouter({
  get: protectedProcedure
    .input(z.object({ id: z.string() }))
    .query(async ({ ctx, input }) => {
      if (!(await canRead(ctx.session.user.id, input.id))) {
        fail("NOT_FOUND", "No such note");
      }
      return (await noteDetail(input.id))!;
    }),

  /** The owner moves a note to another folder or space they're in. */
  move: protectedProcedure
    .input(
      z.object({
        id: z.string(),
        spaceId: z.string(),
        folderId: z.string().nullable(),
      }),
    )
    .mutation(async ({ ctx, input }) => {
      await requireOwnNote(ctx.session.user.id, input.id);
      await requireRole(ctx.session.user.id, input.spaceId);
      if (input.folderId) await requireFolderIn(input.spaceId, input.folderId);
      await ctx.db
        .update(notes)
        .set({ spaceId: input.spaceId, folderId: input.folderId })
        .where(eq(notes.id, input.id));
    }),

  /** Takes the note off the server. The Mac keeps its copy. */
  remove: protectedProcedure
    .input(z.object({ id: z.string() }))
    .mutation(async ({ ctx, input }) => {
      await requireOwnNote(ctx.session.user.id, input.id);
      await deleteNotes([input.id]);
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
      }),
    )
    .mutation(async ({ ctx, input }) => ({
      token: await linkFor(ctx.session.user.id, input.id, input.access),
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
