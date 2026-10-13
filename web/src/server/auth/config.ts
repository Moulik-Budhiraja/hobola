import { DrizzleAdapter } from "@auth/drizzle-adapter";
import { eq } from "drizzle-orm";
import { type DefaultSession, type NextAuthConfig } from "next-auth";
import Google from "next-auth/providers/google";

import { env } from "~/env";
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

export const authConfig = {
  providers: [
    Google({
      // Shows the domain's accounts first in Google's account picker.
      authorization: { params: { hd: env.ALLOWED_EMAIL_DOMAIN } },
    }),
  ],
  pages: { signIn: "/signin", error: "/signin" },
  adapter: DrizzleAdapter(db, {
    usersTable: users,
    accountsTable: accounts,
    sessionsTable: sessions,
    verificationTokensTable: verificationTokens,
  }),
  callbacks: {
    // Google's `hd` claim is only present for Workspace accounts, so a
    // personal account with a lookalike address can't get in.
    signIn: ({ profile }) => {
      const domain = env.ALLOWED_EMAIL_DOMAIN;
      return (
        profile?.email_verified === true &&
        profile.hd === domain &&
        typeof profile.email === "string" &&
        profile.email.toLowerCase().endsWith(`@${domain}`)
      );
    },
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
