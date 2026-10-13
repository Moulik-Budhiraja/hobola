import { requireUser } from "~/server/session";

export const metadata = { title: "Sign in to Hobola" };

/** Opened by the Mac or iPhone app. Confirming sends a token back to it through hobola://. */
export default async function ConnectPage({
  searchParams,
}: {
  searchParams: Promise<{ state?: string; name?: string; kind?: string }>;
}) {
  const params = await searchParams;
  const kind = params.kind === "phone" ? "phone" : "mac";
  const { state = "", name = kind === "phone" ? "iPhone" : "Mac" } = params;
  const user = await requireUser(
    `/connect?${new URLSearchParams({ state, name, kind }).toString()}`,
  );
  return (
    <main className="flex min-h-dvh flex-col items-center justify-center gap-6 px-4 text-center">
      <h1 className="font-serif text-[34px] tracking-[-0.02em]">
        Sign in on {name}
      </h1>
      <p className="text-text-2">
        {kind === "phone"
          ? `Hobola on this iPhone will upload recordings as ${user.email}.`
          : `Hobola on this Mac will publish notes as ${user.email}.`}
      </p>
      <form method="post" action="/api/connect">
        <input type="hidden" name="state" value={state} />
        <input type="hidden" name="name" value={name} />
        <input type="hidden" name="kind" value={kind} />
        <button className="bg-accent rounded-lg px-4 py-2 text-[14px] font-medium text-white">
          Open Hobola
        </button>
      </form>
    </main>
  );
}
