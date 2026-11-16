import { eq } from "drizzle-orm";
import { z } from "zod";

import { db } from "~/server/db";
import { devices } from "~/server/db/schema";
import { fail } from "~/server/library";
import { macRoute } from "~/server/mac";

const catalog = z.object({
  tools: z
    .array(
      z.object({
        name: z.string().regex(/^[A-Za-z0-9_.-]{1,64}$/),
        title: z.string().max(200).optional(),
        description: z.string().max(10_000),
        inputSchema: z.record(z.unknown()),
        annotations: z.record(z.unknown()).optional(),
      }),
    )
    .max(200),
});

const maxBytes = 200_000;

/** The Mac's tools for AI apps, which /mcp lists and relays calls to. */
export const PUT = macRoute(async (user, request) => {
  if (user.device.kind !== "mac") fail("FORBIDDEN", "Only a Mac has tools");
  const text = await request.text();
  if (Buffer.byteLength(text) > maxBytes) {
    fail("PAYLOAD_TOO_LARGE", "The catalog is over 200 KB");
  }
  let json: unknown;
  try {
    json = JSON.parse(text);
  } catch {
    fail("BAD_REQUEST", "Expected JSON");
  }
  const { tools } = catalog.parse(json);
  await db
    .update(devices)
    .set({ agentTools: tools, agentToolsAt: new Date() })
    .where(eq(devices.id, user.device.id));
  return { ok: true };
});
