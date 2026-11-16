import { z } from "zod";

import { fail } from "~/server/library";
import { macRoute } from "~/server/mac";
import { resolveCall } from "~/server/relay";

const result = z.object({
  text: z.string().max(1_000_000),
  isError: z.boolean(),
});

/** The Mac's answer to a tool call it took from /api/mac/agent/next. */
export const POST = macRoute(
  async (user, request, { params }: { params: Promise<{ id: string }> }) => {
    const { id } = await params;
    const body = result.parse(await request.json());
    if (!resolveCall(user.device.id, id, body)) {
      fail("NOT_FOUND", "No such call, or it timed out");
    }
    return { ok: true };
  },
);
