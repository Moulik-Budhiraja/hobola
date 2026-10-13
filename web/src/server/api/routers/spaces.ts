import { and, asc, eq } from "drizzle-orm";
import { z } from "zod";

import { createTRPCRouter, protectedProcedure } from "~/server/api/trpc";
import { spaceInvites, spaceMembers, spaces, users } from "~/server/db/schema";
import { env } from "~/env";
import {
  deleteSpace,
  fail,
  members,
  notesIn,
  recentNotes,
  requireRole,
  spacesFor,
} from "~/server/library";

const name = z.string().trim().min(1).max(120);

export const spacesRouter = createTRPCRouter({
  list: protectedProcedure.query(({ ctx }) => spacesFor(ctx.session.user.id)),

  recent: protectedProcedure.query(({ ctx }) =>
    recentNotes(ctx.session.user.id),
  ),

  get: protectedProcedure
    .input(z.object({ id: z.string() }))
    .query(async ({ ctx, input }) => {
      const role = await requireRole(ctx.session.user.id, input.id);
      const space = (await spacesFor(ctx.session.user.id)).find(
        (s) => s.id === input.id,
      )!;
      return { ...space, role, notes: await notesIn(input.id) };
    }),

  create: protectedProcedure
    .input(z.object({ name }))
    .mutation(async ({ ctx, input }) => {
      const [space] = await ctx.db
        .insert(spaces)
        .values({ name: input.name, createdById: ctx.session.user.id })
        .returning({ id: spaces.id });
      await ctx.db.insert(spaceMembers).values({
        spaceId: space!.id,
        userId: ctx.session.user.id,
        role: "owner",
      });
      return space!;
    }),

  rename: protectedProcedure
    .input(z.object({ id: z.string(), name }))
    .mutation(async ({ ctx, input }) => {
      await requireRole(ctx.session.user.id, input.id, ["owner"]);
      await ctx.db
        .update(spaces)
        .set({ name: input.name })
        .where(eq(spaces.id, input.id));
    }),

  delete: protectedProcedure
    .input(z.object({ id: z.string() }))
    .mutation(async ({ ctx, input }) => {
      await requireRole(ctx.session.user.id, input.id, ["owner"]);
      await deleteSpace(input.id);
    }),

  members: protectedProcedure
    .input(z.object({ id: z.string() }))
    .query(async ({ ctx, input }) => {
      await requireRole(ctx.session.user.id, input.id);
      const joined = await ctx.db
        .select({
          id: users.id,
          name: users.name,
          email: users.email,
          image: users.image,
          role: spaceMembers.role,
        })
        .from(spaceMembers)
        .innerJoin(users, eq(users.id, spaceMembers.userId))
        .where(eq(spaceMembers.spaceId, input.id))
        .orderBy(asc(users.name));
      const invited = await ctx.db
        .select({ email: spaceInvites.email })
        .from(spaceInvites)
        .where(eq(spaceInvites.spaceId, input.id))
        .orderBy(asc(spaceInvites.email));
      return { joined, invited: invited.map((i) => i.email) };
    }),

  /** Everyone who has signed in, for the invite field's suggestions. */
  people: protectedProcedure.query(() => members()),

  /** Adds someone who has signed in, or keeps an invite until they do. */
  invite: protectedProcedure
    .input(z.object({ id: z.string(), email: z.string().trim().email() }))
    .mutation(async ({ ctx, input }) => {
      await requireRole(ctx.session.user.id, input.id, ["owner"]);
      const email = input.email.toLowerCase();
      if (!email.endsWith(`@${env.ALLOWED_EMAIL_DOMAIN}`)) {
        fail("BAD_REQUEST", `Only @${env.ALLOWED_EMAIL_DOMAIN} addresses`);
      }
      const [user] = await ctx.db
        .select({ id: users.id })
        .from(users)
        .where(eq(users.email, email));
      if (user) {
        await ctx.db
          .insert(spaceMembers)
          .values({ spaceId: input.id, userId: user.id, role: "member" })
          .onConflictDoNothing();
      } else {
        await ctx.db
          .insert(spaceInvites)
          .values({
            spaceId: input.id,
            email,
            invitedById: ctx.session.user.id,
          })
          .onConflictDoNothing();
      }
    }),

  cancelInvite: protectedProcedure
    .input(z.object({ id: z.string(), email: z.string() }))
    .mutation(async ({ ctx, input }) => {
      await requireRole(ctx.session.user.id, input.id, ["owner"]);
      await ctx.db
        .delete(spaceInvites)
        .where(
          and(
            eq(spaceInvites.spaceId, input.id),
            eq(spaceInvites.email, input.email),
          ),
        );
    }),

  /** Owners can remove anyone and change roles. Members can leave. */
  removeMember: protectedProcedure
    .input(z.object({ id: z.string(), userId: z.string() }))
    .mutation(async ({ ctx, input }) => {
      const me = ctx.session.user.id;
      const role = await requireRole(me, input.id);
      if (input.userId !== me && role !== "owner") fail("FORBIDDEN");
      const owners = await ctx.db
        .select({ userId: spaceMembers.userId })
        .from(spaceMembers)
        .where(
          and(
            eq(spaceMembers.spaceId, input.id),
            eq(spaceMembers.role, "owner"),
          ),
        );
      if (owners.length === 1 && owners[0]!.userId === input.userId) {
        fail("BAD_REQUEST", "A space needs an owner");
      }
      await ctx.db
        .delete(spaceMembers)
        .where(
          and(
            eq(spaceMembers.spaceId, input.id),
            eq(spaceMembers.userId, input.userId),
          ),
        );
    }),

  setRole: protectedProcedure
    .input(
      z.object({
        id: z.string(),
        userId: z.string(),
        role: z.enum(["owner", "member"]),
      }),
    )
    .mutation(async ({ ctx, input }) => {
      await requireRole(ctx.session.user.id, input.id, ["owner"]);
      if (input.role === "member") {
        const owners = await ctx.db
          .select({ userId: spaceMembers.userId })
          .from(spaceMembers)
          .where(
            and(
              eq(spaceMembers.spaceId, input.id),
              eq(spaceMembers.role, "owner"),
            ),
          );
        if (owners.length === 1 && owners[0]!.userId === input.userId) {
          fail("BAD_REQUEST", "A space needs an owner");
        }
      }
      await ctx.db
        .update(spaceMembers)
        .set({ role: input.role })
        .where(
          and(
            eq(spaceMembers.spaceId, input.id),
            eq(spaceMembers.userId, input.userId),
          ),
        );
    }),
});
