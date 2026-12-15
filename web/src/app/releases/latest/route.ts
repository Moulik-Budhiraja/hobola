import { latestRelease } from "~/server/releases";

/** A stable link for organizations that share this publisher's Mac build. */
export async function GET() {
  const release = await latestRelease();
  const path = release && new URL(release.url).pathname;
  if (!path || !/^\/releases\/[A-Za-z0-9._-]+\.dmg$/.test(path)) {
    return new Response("No Mac release yet", { status: 404 });
  }
  return new Response(null, {
    status: 307,
    headers: { Location: path, "Cache-Control": "no-store" },
  });
}
