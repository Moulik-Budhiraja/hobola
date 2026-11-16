import { handleMcp, mcpNotAllowed, mcpPreflight } from "~/server/mcp/server";

export const dynamic = "force-dynamic";
// A call relayed to a Mac waits for it, up to a minute.
export const maxDuration = 90;

/** The MCP server AI apps connect to, with tokens from /oauth/token. */
export const POST = handleMcp;
export const GET = mcpNotAllowed;
export const DELETE = mcpNotAllowed;
export const OPTIONS = mcpPreflight;
