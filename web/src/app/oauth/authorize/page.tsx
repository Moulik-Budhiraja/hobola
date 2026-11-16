import { headers } from "next/headers";
import { redirect } from "next/navigation";

import {
  findClient,
  isOurResource,
  redirectBack,
  redirectMatches,
  signRequest,
} from "~/server/oauth";
import { requireUser } from "~/server/session";

export const metadata = { title: "Connect to Hobola" };

type Params = Record<string, string | string[] | undefined>;

function Problem({ text }: { text: string }) {
  return (
    <main className="flex min-h-dvh flex-col items-center justify-center gap-4 px-4 text-center">
      <h1 className="font-serif text-[34px] tracking-[-0.02em]">
        Can’t connect
      </h1>
      <p className="text-text-2">{text}</p>
    </main>
  );
}

/**
 * Where an AI app sends someone to connect it (OAuth's authorization
 * endpoint). Allowing it posts to /api/oauth/approve.
 */
export default async function AuthorizePage({
  searchParams,
}: {
  searchParams: Promise<Params>;
}) {
  const raw = await searchParams;
  const param = (key: string) => {
    const value = raw[key];
    return typeof value === "string" ? value : undefined;
  };
  const query = new URLSearchParams();
  for (const [key, value] of Object.entries(raw)) {
    if (typeof value === "string") query.set(key, value);
  }

  // Until the client and its redirect are known good, errors stay here
  // rather than going to an address nobody vouched for.
  const client = await findClient(param("client_id") ?? "");
  if (!client) return <Problem text="This app isn’t registered." />;
  const redirectUri = param("redirect_uri");
  if (!redirectUri || !redirectMatches(client.redirectUris, redirectUri)) {
    return <Problem text="This app’s return address doesn’t match." />;
  }

  const state = param("state") ?? null;
  const fail = (error: string, description: string): never =>
    redirect(
      redirectBack(redirectUri, {
        error,
        error_description: description,
        state,
      }),
    );
  if (param("response_type") !== "code") {
    fail("unsupported_response_type", "Only response_type=code");
  }
  const challenge = param("code_challenge") ?? "";
  if (
    param("code_challenge_method") !== "S256" ||
    !/^[A-Za-z0-9_-]{43}$/.test(challenge)
  ) {
    fail("invalid_request", "PKCE with code_challenge_method=S256 is required");
  }
  const resource = param("resource");
  const heads = await headers();
  if (resource !== undefined && !isOurResource(resource, heads)) {
    fail("invalid_target", "This server only issues tokens for /mcp");
  }

  const user = await requireUser(`/oauth/authorize?${query.toString()}`);
  const signed = signRequest({
    clientId: client.id,
    redirectUri,
    codeChallenge: challenge,
    state,
    userId: user.id,
    expires: Date.now() + 10 * 60_000,
  });
  const host = new URL(redirectUri).hostname;
  return (
    <main className="flex min-h-dvh flex-col items-center justify-center gap-6 px-4 text-center">
      <h1 className="font-serif text-[34px] tracking-[-0.02em]">
        Connect {client.name} to Hobola
      </h1>
      <p className="text-text-2">
        {host} can read and change your notes as {user.email}.
      </p>
      <form
        method="post"
        action="/api/oauth/approve"
        className="flex items-center gap-2"
      >
        <input type="hidden" name="request" value={signed} />
        <button
          name="decision"
          value="deny"
          className="border-line bg-bg hover:bg-fill rounded-lg border px-4 py-2 text-[14px] font-medium"
        >
          Cancel
        </button>
        <button
          name="decision"
          value="allow"
          className="bg-accent rounded-lg px-4 py-2 text-[14px] font-medium text-white"
        >
          Allow
        </button>
      </form>
    </main>
  );
}
