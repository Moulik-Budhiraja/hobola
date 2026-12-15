import { DrizzleAdapter } from "@auth/drizzle-adapter";
import { eq } from "drizzle-orm";
import { type DefaultSession, type NextAuthConfig } from "next-auth";
import Google from "next-auth/providers/google";

import { access } from "~/server/domain";
import { db } from "~/server/db";
import {
  accounts,
  sessions,
  spaceInvites,
  spaceMembers,
  users,
  verificationTokens,
} from "~/server/db/schema";

declare module "next-auth" {
  interface Session extends DefaultSession {
    user: { id: string } & DefaultSession["user"];
  }
}

/** Turns invites sent to this address before they signed in into memberships. */
export async function acceptInvites(userId: string, email: string) {
  const invites = await db
    .select()
    .from(spaceInvites)
    .where(eq(spaceInvites.email, email.toLowerCase()));
  for (const invite of invites) {
    await db
      .insert(spaceMembers)
      .values({ spaceId: invite.spaceId, userId, role: "member" })
      .onConflictDoNothing();
  }
  await db
    .delete(spaceInvites)
    .where(eq(spaceInvites.email, email.toLowerCase()));
}

const adapter = DrizzleAdapter(db, {
  usersTable: users,
  accountsTable: accounts,
  sessionsTable: sessions,
  verificationTokensTable: verificationTokens,
});

export const authConfig = {
  providers: [
    Google(
      access.workspace
        ? { authorization: { params: { hd: access.workspace } } }
        : {},
    ),
  ],
  pages: { signIn: "/signin", error: "/signin" },
  adapter: {
    ...adapter,
    async getSessionAndUser(token) {
      const session = await adapter.getSessionAndUser!(token);
      return session && access.allowsEmail(session.user.email) ? session : null;
    },
  },
  callbacks: {
    signIn: ({ profile }) => access.allowsGoogle(profile),
    session: ({ session, user }) => ({
      ...session,
      user: { ...session.user, id: user.id },
    }),
  },
  events: {
    signIn: async ({ user }) => {
      if (user.id && user.email) await acceptInvites(user.id, user.email);
    },
  },
} satisfies NextAuthConfig;
