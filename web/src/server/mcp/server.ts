import "server-only";

import { TRPCError } from "@trpc/server";
import { NextResponse } from "next/server";
import { ZodError } from "zod";
import { z } from "zod/v4";

import { connectorUser, type ConnectorUser, issuer } from "~/server/oauth";

import { callMacTool, macTools } from "./mac";
import { contextFor, jsonSchema, serverTools } from "./tools";

// A stateless MCP server over Streamable HTTP: each POST carries JSON-RPC
// and gets plain JSON back, with no sessions and no event streams.

const versions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"];

const instructions = `Hobola is a Mac app that records conversations and turns them into notes. Notes are synced to this server, where they sit in their owner's My notes and can be filed in shared spaces and folders. In a note, people appear as handles like @S2; get_note shows who each one is. Notes on the server have IDs (search_notes and list_notes show them); a note of the person's own also shows "On your Mac: T42", the topic's ID on their Mac. Some tools, such as those about speakers, topics and transcripts on the Mac, run on the person's Mac: they need it awake with Hobola running and signed in (list_macs shows whether it is). Changes take effect straight away, as if the person made them, so confirm anything destructive with them first.`;

const allowedOrigins = [
  /^https:\/\/([a-z0-9-]+\.)*claude\.ai$/,
  /^https:\/\/([a-z0-9-]+\.)*chatgpt\.com$/,
  /^https:\/\/([a-z0-9-]+\.)*openai\.com$/,
  /^http:\/\/(localhost|127\.0\.0\.1)(:\d+)?$/,
];

function originAllowed(request: Request) {
  const origin = request.headers.get("origin");
  if (!origin) return true;
  return (
    origin === issuer(request) || allowedOrigins.some((r) => r.test(origin))
  );
}

function cors(request: Request): Record<string, string> {
  const origin = request.headers.get("origin");
  return {
    ...(origin && originAllowed(request)
      ? { "Access-Control-Allow-Origin": origin, Vary: "Origin" }
      : {}),
    "Access-Control-Allow-Methods": "POST, GET, DELETE, OPTIONS",
    "Access-Control-Allow-Headers":
      "Authorization, Content-Type, Accept, Mcp-Protocol-Version, Mcp-Session-Id, Last-Event-ID",
    "Access-Control-Expose-Headers": "WWW-Authenticate, Mcp-Session-Id",
  };
}

export function mcpPreflight(request: Request) {
  return new NextResponse(null, { status: 204, headers: cors(request) });
}

function unauthorized(request: Request, hadToken: boolean) {
  const metadata = `${issuer(request)}/.well-known/oauth-protected-resource/mcp`;
  const challenge = hadToken
    ? `Bearer resource_metadata="${metadata}", error="invalid_token", error_description="The access token is invalid or expired"`
    : `Bearer resource_metadata="${metadata}"`;
  return NextResponse.json(
    { error: hadToken ? "invalid_token" : "unauthorized" },
    {
      status: 401,
      headers: { ...cors(request), "WWW-Authenticate": challenge },
    },
  );
}

/** Checks the origin and the bearer token, or the response that refuses them. */
async function authenticate(
  request: Request,
): Promise<ConnectorUser | Response> {
  if (!originAllowed(request)) {
    return NextResponse.json({ error: "Origin not allowed" }, { status: 403 });
  }
  const header = request.headers.get("authorization") ?? "";
  const token = /^Bearer\s+/i.test(header)
    ? header.replace(/^Bearer\s+/i, "").trim()
    : "";
  if (!token) return unauthorized(request, false);
  const user = await connectorUser(token);
  return user ?? unauthorized(request, true);
}

/** GET and DELETE: no event stream and no sessions here. */
export async function mcpNotAllowed(request: Request) {
  const user = await authenticate(request);
  if (user instanceof Response) return user;
  return new NextResponse(null, {
    status: 405,
    headers: { ...cors(request), Allow: "POST" },
  });
}

type Message = {
  jsonrpc?: unknown;
  id?: unknown;
  method?: unknown;
  params?: unknown;
};

const rpcError = (id: unknown, code: number, message: string) => ({
  jsonrpc: "2.0",
  id: id ?? null,
  error: { code, message },
});

export async function handleMcp(request: Request) {
  const user = await authenticate(request);
  if (user instanceof Response) return user;
  const headers = cors(request);
  const reply = (body: unknown, status = 200) =>
    NextResponse.json(body, { status, headers });

  if (Number(request.headers.get("content-length") ?? 0) > 1_000_000) {
    return reply(rpcError(null, -32600, "Request too large"), 413);
  }
  let body: unknown;
  try {
    body = await request.json();
  } catch {
    return reply(rpcError(null, -32700, "Parse error"), 400);
  }
  const batch = Array.isArray(body);
  const messages = (batch ? body : [body]) as Message[];
  if (messages.length === 0 || messages.length > 50) {
    return reply(rpcError(null, -32600, "Invalid request"), 400);
  }
  const site = issuer(request);
  const responses = [];
  for (const message of messages) {
    const response = await handleMessage(message, user, site);
    if (response) responses.push(response);
  }
  // Only notifications or responses: accepted, nothing to say.
  if (responses.length === 0) {
    return new NextResponse(null, { status: 202, headers });
  }
  return reply(batch ? responses : responses[0]);
}

async function handleMessage(
  message: Message,
  user: ConnectorUser,
  site: string,
) {
  if (!message || typeof message !== "object" || message.jsonrpc !== "2.0") {
    return rpcError(message?.id, -32600, "Invalid request");
  }
  const isRequest = "id" in message && message.id !== null;
  if (typeof message.method !== "string") {
    // A response from the client to something we never ask: ignored.
    return isRequest ? rpcError(message.id, -32600, "Invalid request") : null;
  }
  if (!isRequest) return null;
  const result = (value: unknown) => ({
    jsonrpc: "2.0",
    id: message.id,
    result: value,
  });
  const params = (message.params ?? {}) as Record<string, unknown>;
  switch (message.method) {
    case "initialize": {
      const asked = params.protocolVersion;
      return result({
        protocolVersion:
          typeof asked === "string" && versions.includes(asked)
            ? asked
            : versions[0],
        capabilities: { tools: { listChanged: false } },
        serverInfo: {
          name: "hobola",
          title: "Hobola",
          version: process.env.APP_VERSION ?? "1.0.0",
        },
        instructions,
      });
    }
    case "ping":
      return result({});
    case "tools/list":
      return result({ tools: await listTools(user) });
    case "tools/call": {
      const name = params.name;
      const args = params.arguments ?? {};
      if (typeof name !== "string") {
        return rpcError(message.id, -32602, "params.name is required");
      }
      if (typeof args !== "object" || Array.isArray(args)) {
        return rpcError(
          message.id,
          -32602,
          "params.arguments must be an object",
        );
      }
      const outcome = await callTool(
        user,
        site,
        name,
        args as Record<string, unknown>,
      );
      if (!outcome)
        return rpcError(message.id, -32602, `Unknown tool: ${name}`);
      return result({
        content: [{ type: "text", text: outcome.text }],
        ...(outcome.isError ? { isError: true } : {}),
      });
    }
    default:
      return rpcError(
        message.id,
        -32601,
        `Method not found: ${message.method}`,
      );
  }
}

async function listTools(user: ConnectorUser) {
  const own = serverTools.map((t) => ({
    name: t.name,
    title: t.title,
    description: t.description,
    inputSchema: jsonSchema(t.input),
    annotations: { title: t.title, ...t.annotations },
  }));
  const taken = new Set(own.map((t) => t.name));
  return [...own, ...(await macTools(user.id, taken))];
}

async function callTool(
  user: ConnectorUser,
  site: string,
  name: string,
  args: Record<string, unknown>,
) {
  const tool = serverTools.find((t) => t.name === name);
  if (!tool) {
    const relayed = await callMacTool(user.id, name, args, user.connector.name);
    return relayed.found ? relayed.result : null;
  }
  const parsed = tool.input.safeParse(args);
  if (!parsed.success) {
    return {
      isError: true,
      text: `Invalid arguments: ${parsed.error.issues
        .map((i) => `${i.path.join(".") || "(arguments)"}: ${i.message}`)
        .join("; ")}`,
    };
  }
  try {
    const text = await tool.run(parsed.data as never, contextFor(user, site));
    return { isError: false, text };
  } catch (error) {
    return { isError: true, text: errorText(error) };
  }
}

const codeText: Partial<Record<TRPCError["code"], string>> = {
  NOT_FOUND: "Not found, or you can't see it.",
  FORBIDDEN: "You aren't allowed to do that.",
  UNAUTHORIZED: "You aren't signed in.",
  CONFLICT: "That conflicts with how things are now.",
};

function errorText(error: unknown) {
  if (error instanceof TRPCError) {
    if (error.cause instanceof ZodError) {
      return `Invalid arguments: ${error.cause.issues.map((i) => `${i.path.join(".")}: ${i.message}`).join("; ")}`;
    }
    const message =
      error.message && error.message !== error.code ? error.message : null;
    return message ?? codeText[error.code] ?? "That didn't work.";
  }
  if (error instanceof z.ZodError) return `Invalid arguments: ${error.message}`;
  console.error(error);
  return "Something went wrong on the server. Try again.";
}
