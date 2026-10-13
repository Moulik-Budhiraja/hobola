import "server-only";

import { redirect } from "next/navigation";

import { auth } from "~/server/auth";

/** The signed-in user, or a redirect to sign in. */
export async function requireUser(callbackUrl = "/") {
  const session = await auth();
  if (!session?.user)
    redirect(`/signin?callbackUrl=${encodeURIComponent(callbackUrl)}`);
  return {
    id: session.user.id,
    name: session.user.name ?? session.user.email ?? "You",
    email: session.user.email ?? "",
  };
}
