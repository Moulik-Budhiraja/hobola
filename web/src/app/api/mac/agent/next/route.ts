import { fail } from "~/server/library";
import { macRoute } from "~/server/mac";
import { nextFor } from "~/server/relay";

export const dynamic = "force-dynamic";

/**
 * The Mac's long poll for tool calls from AI apps: one call, or 204 after 25
 * seconds with none. While a poll is open the Mac counts as online.
 */
export const GET = macRoute(async (user, request) => {
  if (user.device.kind !== "mac") fail("FORBIDDEN", "Only a Mac takes calls");
  const next = await nextFor(user.device.id, request.signal);
  return next ?? new Response(null, { status: 204 });
});
