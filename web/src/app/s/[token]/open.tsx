import { headers } from "next/headers";
import { notFound, redirect } from "next/navigation";
import { userAgent } from "next/server";

import { auth } from "~/server/auth";
import { openLink } from "~/server/library";

/** Link previews in chat apps, which never sign in. */
async function isLinkPreview() {
  const agent = userAgent({ headers: await headers() });
  return agent.isBot || /TelegramBot|Iframely|Embedly/i.test(agent.ua);
}

/**
 * What a share link opens for whoever is reading, or the page to show
 * instead when they have to sign in or can't see it. `path` is where
 * signing in comes back to.
 */
export async function openShared(token: string, path: string) {
  const session = await auth();
  const userId = session?.user.id ?? null;
  const result = await openLink(token, userId);
  if (result.state === "missing") notFound();
  // Previews get this page's card instead of the sign-in page's.
  if (result.state === "needsSignIn" && !(await isLinkPreview()))
    redirect(`/signin?callbackUrl=${encodeURIComponent(path)}`);
  if (result.state === "needsSignIn" || result.state === "denied") {
    return {
      kind: "page" as const,
      page: (
        <main className="text-text-2 flex min-h-dvh items-center justify-center px-4">
          {result.state === "denied"
            ? "This is only for people in its space."
            : "Sign in to read this."}
        </main>
      ),
    };
  }
  return { kind: "open" as const, result, userId };
}
