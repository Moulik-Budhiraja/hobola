import { appcast } from "~/server/releases";

export const dynamic = "force-dynamic";

/** Sparkle's update feed. Public, since the app checks it without signing in. */
export async function GET() {
  const xml = await appcast();
  if (!xml) return new Response("No releases yet", { status: 404 });
  return new Response(xml, {
    headers: {
      "Content-Type": "application/xml; charset=utf-8",
      "Cache-Control": "no-cache",
    },
  });
}
