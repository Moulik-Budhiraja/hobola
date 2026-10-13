import { eq } from "drizzle-orm";
import { z } from "zod";

import { createTRPCRouter, protectedProcedure } from "~/server/api/trpc";
import { type db as database } from "~/server/db";
import { folderMembers, folders, notes } from "~/server/db/schema";
import {
  fail,
  folderAccess,
  folderPath,
  requireFolderVisible,
  requireRole,
  setFolderAccess,
} from "~/server/library";

type Database = typeof database;

const name = z.string().trim().min(1).max(120);

/** A folder this person can see, or a failure. */
async function visibleFolder(db: Database, userId: string, id: string) {
  const [folder] = await db
    .select({ spaceId: folders.spaceId, parentId: folders.parentId })
    .from(folders)
    .where(eq(folders.id, id));
  if (!folder) fail("NOT_FOUND", "No such folder");
  await requireRole(userId, folder.spaceId);
  await requireFolderVisible(userId, folder.spaceId, id);
  return folder;
}

/** Anyone who can see a folder can organise it and change who sees it. */
export const foldersRouter = createTRPCRouter({
  create: protectedProcedure
    .input(
      z.object({
        /** Made by the browser, so the new folder can show before it's saved. */
        id: z.string().uuid().optional(),
        spaceId: z.string(),
        parentId: z.string().nullable(),
        name,
      }),
    )
    .mutation(async ({ ctx, input }) => {
      await requireRole(ctx.session.user.id, input.spaceId);
      if (input.parentId) {
        await requireFolderVisible(
          ctx.session.user.id,
          input.spaceId,
          input.parentId,
        );
      }
      const [folder] = await ctx.db
        .insert(folders)
        .values({ ...input, id: input.id ?? undefined })
        .returning({ id: folders.id });
      return folder!;
    }),

  rename: protectedProcedure
    .input(z.object({ id: z.string(), name }))
    .mutation(async ({ ctx, input }) => {
      await visibleFolder(ctx.db, ctx.session.user.id, input.id);
      await ctx.db
        .update(folders)
        .set({ name: input.name })
        .where(eq(folders.id, input.id));
    }),

  /** Moves a folder under another one in the same space, or to the top. */
  move: protectedProcedure
    .input(z.object({ id: z.string(), parentId: z.string().nullable() }))
    .mutation(async ({ ctx, input }) => {
      const folder = await visibleFolder(ctx.db, ctx.session.user.id, input.id);
      if (input.parentId) {
        await requireFolderVisible(
          ctx.session.user.id,
          folder.spaceId,
          input.parentId,
        );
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
      const folder = await visibleFolder(ctx.db, ctx.session.user.id, input.id);
      await ctx.db.transaction(async (tx) => {
        await tx
          .update(folders)
          .set({ parentId: folder.parentId })
          .where(eq(folders.parentId, input.id));
        await tx
          .update(notes)
          .set({ folderId: folder.parentId })
          .where(eq(notes.folderId, input.id));
        await tx
          .delete(folderMembers)
          .where(eq(folderMembers.folderId, input.id));
        await tx.delete(folders).where(eq(folders.id, input.id));
      });
    }),

  access: protectedProcedure
    .input(z.object({ id: z.string() }))
    .query(({ ctx, input }) => folderAccess(ctx.session.user.id, input.id)),

  setAccess: protectedProcedure
    .input(
      z.object({
        id: z.string(),
        restricted: z.boolean(),
        memberIds: z.array(z.string()).max(500),
      }),
    )
    .mutation(({ ctx, input }) =>
      setFolderAccess(
        ctx.session.user.id,
        input.id,
        input.restricted,
        input.memberIds,
      ),
    ),
});
