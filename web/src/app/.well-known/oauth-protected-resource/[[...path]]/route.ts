import { preflight } from "~/server/oauth";
import { protectedResourceMetadata } from "~/server/oauth-metadata";

export const dynamic = "force-dynamic";

/** Served at the root and at /mcp's path-suffixed address. */
export const GET = (request: Request) => protectedResourceMetadata(request);
export const OPTIONS = preflight;
