import { eq } from "drizzle-orm";
import { z } from "zod";

import { createTRPCRouter, protectedProcedure } from "~/server/api/trpc";
import { type db as database } from "~/server/db";
import { folders, notes } from "~/server/db/schema";
import {
  fail,
  folderPath,
  notesIn,
  requireFolderIn,
  requireRole,
} from "~/server/library";

type Database = typeof database;

const name = z.string().trim().min(1).max(120);

async function folderSpace(db: Database, id: string) {
  const [folder] = await db
    .select({ spaceId: folders.spaceId, parentId: folders.parentId })
    .from(folders)
    .where(eq(folders.id, id));
  if (!folder) fail("NOT_FOUND", "No such folder");
  return folder;
}

/** Any member of a space can organise its folders. */
export const foldersRouter = createTRPCRouter({
  get: protectedProcedure
    .input(z.object({ id: z.string() }))
    .query(async ({ ctx, input }) => {
      const folder = await folderSpace(ctx.db, input.id);
      await requireRole(ctx.session.user.id, folder.spaceId);
      return {
        spaceId: folder.spaceId,
        path: await folderPath(input.id),
        notes: await notesIn(folder.spaceId, input.id),
      };
    }),

  create: protectedProcedure
    .input(
      z.object({ spaceId: z.string(), parentId: z.string().nullable(), name }),
    )
    .mutation(async ({ ctx, input }) => {
      await requireRole(ctx.session.user.id, input.spaceId);
      if (input.parentId) await requireFolderIn(input.spaceId, input.parentId);
      const [folder] = await ctx.db
        .insert(folders)
        .values(input)
        .returning({ id: folders.id });
      return folder!;
    }),

  rename: protectedProcedure
    .input(z.object({ id: z.string(), name }))
    .mutation(async ({ ctx, input }) => {
      const folder = await folderSpace(ctx.db, input.id);
      await requireRole(ctx.session.user.id, folder.spaceId);
      await ctx.db
        .update(folders)
        .set({ name: input.name })
        .where(eq(folders.id, input.id));
    }),

  /** Moves a folder under another one in the same space, or to the top. */
  move: protectedProcedure
    .input(z.object({ id: z.string(), parentId: z.string().nullable() }))
    .mutation(async ({ ctx, input }) => {
      const folder = await folderSpace(ctx.db, input.id);
      await requireRole(ctx.session.user.id, folder.spaceId);
      if (input.parentId) {
        await requireFolderIn(folder.spaceId, input.parentId);
        const path = await folderPath(input.parentId);
        if (path.some((f) => f.id === input.id)) {
          fail("BAD_REQUEST", "A folder can't go inside itself");
        }
      }
      await ctx.db
        .update(folders)
        .set({ parentId: input.parentId })
        .where(eq(folders.id, input.id));
    }),

  /** Deletes a folder. What was in it moves up to its parent. */
  delete: protectedProcedure
    .input(z.object({ id: z.string() }))
    .mutation(async ({ ctx, input }) => {
      const folder = await folderSpace(ctx.db, input.id);
      await requireRole(ctx.session.user.id, folder.spaceId);
      await ctx.db.transaction(async (tx) => {
        await tx
          .update(folders)
          .set({ parentId: folder.parentId })
          .where(eq(folders.parentId, input.id));
        await tx
          .update(notes)
          .set({ folderId: folder.parentId })
          .where(eq(notes.folderId, input.id));
        await tx.delete(folders).where(eq(folders.id, input.id));
      });
    }),

  /** Notes at the top of a space, outside any folder. */
  root: protectedProcedure
    .input(z.object({ spaceId: z.string() }))
    .query(async ({ ctx, input }) => {
      await requireRole(ctx.session.user.id, input.spaceId);
      return notesIn(input.spaceId, null);
    }),
});
