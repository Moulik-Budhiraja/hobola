import "server-only";

import {
  createHash,
  createHmac,
  randomBytes,
  timingSafeEqual,
} from "node:crypto";
import {
  and,
  desc,
  eq,
  gt,
  inArray,
  isNull,
  lt,
  notInArray,
} from "drizzle-orm";
import { NextResponse } from "next/server";

import { access } from "~/server/domain";
import { db } from "~/server/db";
import {
  connectors,
  connectorTokens,
  oauthClients,
  oauthCodes,
  users,
} from "~/server/db/schema";
import { newToken } from "~/server/library";
import { tokenHash } from "~/server/mac";
import { siteURL } from "~/server/site";

// OAuth 2.1 for AI apps that connect to /mcp, as the MCP authorization spec
// asks: the apps register themselves, a person approves one on the website,
// and it gets short-lived access tokens and a refresh token that changes each
// time it's used. Tokens are stored hashed and work only for /mcp.

export const accessTokenSeconds = 60 * 60;
const refreshTokenSeconds = 90 * 86_400;
const codeSeconds = 5 * 60;

/**
 * This site's origin, which is the authorization server's issuer. A page
 * passes its request headers, a route handler its request.
 */
export function issuer(from?: Request | Headers) {
  if (from instanceof Headers && !process.env.AUTH_URL) {
    const host = from.get("x-forwarded-host") ?? from.get("host");
    const proto = from.get("x-forwarded-proto") ?? "http";
    if (host) return `${proto}://${host}`;
  }
  return new URL(siteURL("/", from instanceof Request ? from : undefined))
    .origin;
}

/** The MCP server's address, which tokens are for. */
export function mcpResource(from?: Request | Headers) {
  return `${issuer(from)}/mcp`;
}

/** Whether a `resource` parameter names our MCP server. */
export function isOurResource(resource: string, from?: Request | Headers) {
  const site = issuer(from);
  const trimmed = resource.replace(/\/+$/, "");
  return trimmed === `${site}/mcp` || trimmed === site;
}

/** CORS for endpoints that browser-based clients call without cookies. */
export const openCors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
  "Access-Control-Allow-Headers":
    "Authorization, Content-Type, Mcp-Protocol-Version",
  "Access-Control-Max-Age": "86400",
};

export function corsJson(body: unknown, status = 200, headers = {}) {
  return NextResponse.json(body, {
    status,
    headers: { ...openCors, "Cache-Control": "no-store", ...headers },
  });
}

export function oauthError(error: string, description: string, status = 400) {
  return corsJson({ error, error_description: description }, status);
}

export const preflight = () =>
  new NextResponse(null, { status: 204, headers: openCors });

// MARK: - Clients

const loopbackHosts = new Set(["localhost", "127.0.0.1", "[::1]"]);

/** https anywhere, or http on this computer for desktop and command-line apps. */
export function validRedirectUri(value: string) {
  if (value.length > 2000) return false;
  let url: URL;
  try {
    url = new URL(value);
  } catch {
    return false;
  }
  if (url.hash || url.username || url.password) return false;
  if (url.protocol === "https:") return true;
  return url.protocol === "http:" && loopbackHosts.has(url.hostname);
}

/** Exact, except that a loopback address may use any port (RFC 8252). */
export function redirectMatches(registered: string[], given: string) {
  if (registered.includes(given)) return true;
  let url: URL;
  try {
    url = new URL(given);
  } catch {
    return false;
  }
  if (url.protocol !== "http:" || !loopbackHosts.has(url.hostname)) {
    return false;
  }
  return registered.some((r) => {
    try {
      const known = new URL(r);
      if (known.protocol !== "http:" || known.hostname !== url.hostname) {
        return false;
      }
      known.port = url.port;
      return known.toString() === url.toString();
    } catch {
      return false;
    }
  });
}

const registrations = ((
  globalThis as { oauthRegistrations?: Map<string, number[]> }
).oauthRegistrations ??= new Map<string, number[]>());

/** At most 20 registrations an hour from one address. */
export function registrationAllowed(request: Request) {
  const address =
    request.headers.get("x-forwarded-for")?.split(",")[0]?.trim() ??
    request.headers.get("x-real-ip") ??
    "unknown";
  const now = Date.now();
  const recent = (registrations.get(address) ?? []).filter(
    (t) => now - t < 3_600_000,
  );
  if (recent.length >= 20) return false;
  recent.push(now);
  registrations.set(address, recent);
  if (registrations.size > 10_000) registrations.clear();
  return true;
}

export async function registerClient(name: string, redirectUris: string[]) {
  // Registrations nobody approved within a day are dropped, so the table
  // stays small whoever calls this.
  const used = db.select({ id: connectors.clientId }).from(connectors);
  const waiting = db.select({ id: oauthCodes.clientId }).from(oauthCodes);
  await db
    .delete(oauthClients)
    .where(
      and(
        lt(oauthClients.createdAt, new Date(Date.now() - 86_400_000)),
        notInArray(oauthClients.id, used),
        notInArray(oauthClients.id, waiting),
      ),
    );
  const id = newToken();
  await db.insert(oauthClients).values({ id, name, redirectUris });
  return id;
}

export async function findClient(id: string) {
  if (!id || id.length > 200) return null;
  const [client] = await db
    .select()
    .from(oauthClients)
    .where(eq(oauthClients.id, id));
  return client ?? null;
}

// MARK: - Consent

/**
 * What the consent form posts back. Signed, so the approval can't be forged
 * from another site or changed on the way: it names the person who saw it.
 */
export type AuthorizeRequest = {
  clientId: string;
  redirectUri: string;
  codeChallenge: string;
  state: string | null;
  userId: string;
  expires: number;
};

const secret = (() => {
  const key = process.env.AUTH_SECRET;
  const g = globalThis as { oauthSecret?: Buffer };
  return key
    ? createHash("sha256").update(`oauth:${key}`).digest()
    : (g.oauthSecret ??= randomBytes(32));
})();

export function signRequest(request: AuthorizeRequest) {
  const payload = Buffer.from(JSON.stringify(request)).toString("base64url");
  const mac = createHmac("sha256", secret).update(payload).digest("base64url");
  return `${payload}.${mac}`;
}

export function verifyRequest(signed: string): AuthorizeRequest | null {
  const [payload, mac] = signed.split(".");
  if (!payload || !mac) return null;
  const expected = createHmac("sha256", secret).update(payload).digest();
  const given = Buffer.from(mac, "base64url");
  if (given.length !== expected.length || !timingSafeEqual(given, expected)) {
    return null;
  }
  try {
    const request = JSON.parse(
      Buffer.from(payload, "base64url").toString(),
    ) as AuthorizeRequest;
    return request.expires > Date.now() ? request : null;
  } catch {
    return null;
  }
}

/** The redirect back to the app, with a code or an error. */
export function redirectBack(
  redirectUri: string,
  params: Record<string, string | null>,
) {
  const url = new URL(redirectUri);
  for (const [key, value] of Object.entries(params)) {
    if (value !== null) url.searchParams.set(key, value);
  }
  return url.toString();
}

export async function issueCode(request: AuthorizeRequest) {
  await db.delete(oauthCodes).where(lt(oauthCodes.expiresAt, new Date()));
  const code = newToken() + newToken();
  await db.insert(oauthCodes).values({
    codeHash: tokenHash(code),
    clientId: request.clientId,
    userId: request.userId,
    redirectUri: request.redirectUri,
    codeChallenge: request.codeChallenge,
    expiresAt: new Date(Date.now() + codeSeconds * 1000),
  });
  return code;
}

// MARK: - Tokens

export type TokenResponse = {
  access_token: string;
  token_type: "Bearer";
  expires_in: number;
  refresh_token: string;
};

async function issueTokens(connectorId: string): Promise<TokenResponse> {
  const access = newToken() + newToken();
  const refresh = newToken() + newToken();
  const now = Date.now();
  await db.insert(connectorTokens).values([
    {
      hash: tokenHash(access),
      connectorId,
      kind: "access",
      expiresAt: new Date(now + accessTokenSeconds * 1000),
    },
    {
      hash: tokenHash(refresh),
      connectorId,
      kind: "refresh",
      expiresAt: new Date(now + refreshTokenSeconds * 1000),
    },
  ]);
  return {
    access_token: access,
    token_type: "Bearer",
    expires_in: accessTokenSeconds,
    refresh_token: refresh,
  };
}

const pkce = (verifier: string) =>
  createHash("sha256").update(verifier).digest("base64url");

type Grant =
  | { ok: true; tokens: TokenResponse }
  | { ok: false; error: string; description: string };

/** Trades a code for a new connection's first tokens. A code works once. */
export async function exchangeCode(input: {
  code: string;
  clientId: string;
  redirectUri: string;
  verifier: string;
}): Promise<Grant> {
  const invalid = (description: string): Grant => ({
    ok: false,
    error: "invalid_grant",
    description,
  });
  // Deleted as it's read, so two requests can't both use it.
  const [code] = await db
    .delete(oauthCodes)
    .where(eq(oauthCodes.codeHash, tokenHash(input.code)))
    .returning();
  if (!code || code.expiresAt.getTime() < Date.now()) {
    return invalid("The code is unknown, used or expired");
  }
  if (code.clientId !== input.clientId) {
    return invalid("The code was issued to another client");
  }
  if (code.redirectUri !== input.redirectUri) {
    return invalid("redirect_uri doesn't match the authorization request");
  }
  if (
    !/^[A-Za-z0-9._~-]{43,128}$/.test(input.verifier) ||
    pkce(input.verifier) !== code.codeChallenge
  ) {
    return invalid("code_verifier doesn't match the code_challenge");
  }
  const client = await findClient(code.clientId);
  if (!client) return invalid("Unknown client");
  // Connecting the same app again replaces its earlier connection.
  const earlier = await db
    .update(connectors)
    .set({ revokedAt: new Date() })
    .where(
      and(
        eq(connectors.userId, code.userId),
        eq(connectors.clientId, code.clientId),
        isNull(connectors.revokedAt),
      ),
    )
    .returning({ id: connectors.id });
  await deleteTokensOf(earlier.map((c) => c.id));
  const [connector] = await db
    .insert(connectors)
    .values({ userId: code.userId, clientId: client.id, name: client.name })
    .returning({ id: connectors.id });
  return { ok: true, tokens: await issueTokens(connector!.id) };
}

/**
 * Swaps a refresh token for new tokens. A refresh token that was already
 * swapped means someone else has a copy, so the connection is ended.
 */
export async function refreshTokens(input: {
  refreshToken: string;
  clientId: string;
}): Promise<Grant> {
  const invalid: Grant = {
    ok: false,
    error: "invalid_grant",
    description: "The refresh token is unknown, expired or revoked",
  };
  const hash = tokenHash(input.refreshToken);
  const [row] = await db
    .select({ token: connectorTokens, connector: connectors })
    .from(connectorTokens)
    .innerJoin(connectors, eq(connectors.id, connectorTokens.connectorId))
    .where(
      and(eq(connectorTokens.hash, hash), eq(connectorTokens.kind, "refresh")),
    );
  if (!row || row.connector.revokedAt) return invalid;
  if (row.connector.clientId !== input.clientId) return invalid;
  if (row.token.expiresAt.getTime() < Date.now()) return invalid;
  // Marked as it's checked, so two requests can't both swap it.
  const swapped = await db
    .update(connectorTokens)
    .set({ usedAt: new Date() })
    .where(and(eq(connectorTokens.hash, hash), isNull(connectorTokens.usedAt)))
    .returning({ hash: connectorTokens.hash });
  if (swapped.length === 0) {
    await revokeConnector(row.connector.id);
    return invalid;
  }
  // Expired tokens of this connection go; swapped refresh tokens stay until
  // they would have expired, to catch their reuse.
  await db
    .delete(connectorTokens)
    .where(
      and(
        eq(connectorTokens.connectorId, row.connector.id),
        lt(connectorTokens.expiresAt, new Date()),
      ),
    );
  return { ok: true, tokens: await issueTokens(row.connector.id) };
}

async function deleteTokensOf(connectorIds: string[]) {
  if (connectorIds.length === 0) return;
  await db
    .delete(connectorTokens)
    .where(inArray(connectorTokens.connectorId, connectorIds));
}

export async function revokeConnector(id: string, userId?: string) {
  const revoked = await db
    .update(connectors)
    .set({ revokedAt: new Date() })
    .where(
      userId
        ? and(eq(connectors.id, id), eq(connectors.userId, userId))
        : eq(connectors.id, id),
    )
    .returning({ id: connectors.id });
  await deleteTokensOf(revoked.map((c) => c.id));
}

export type ConnectorUser = {
  id: string;
  name: string | null;
  email: string;
  image: string | null;
  connector: { id: string; name: string };
};

/** The person and connection an access token belongs to, if it's still good. */
export async function connectorUser(
  token: string,
): Promise<ConnectorUser | null> {
  if (!token) return null;
  const [row] = await db
    .select({ connector: connectors, user: users })
    .from(connectorTokens)
    .innerJoin(connectors, eq(connectors.id, connectorTokens.connectorId))
    .innerJoin(users, eq(users.id, connectors.userId))
    .where(
      and(
        eq(connectorTokens.hash, tokenHash(token)),
        eq(connectorTokens.kind, "access"),
        gt(connectorTokens.expiresAt, new Date()),
        isNull(connectors.revokedAt),
      ),
    );
  if (!row || !access.allowsEmail(row.user.email)) return null;
  // At most one write a minute per connection.
  const last = row.connector.lastUsedAt?.getTime() ?? 0;
  if (Date.now() - last > 60_000) {
    await db
      .update(connectors)
      .set({ lastUsedAt: new Date() })
      .where(eq(connectors.id, row.connector.id));
  }
  const { id, name, email, image } = row.user;
  return {
    id,
    name,
    email,
    image,
    connector: { id: row.connector.id, name: row.connector.name },
  };
}

/** Someone's connected apps, newest first. */
export async function connectorsOf(userId: string) {
  return db
    .select({
      id: connectors.id,
      name: connectors.name,
      createdAt: connectors.createdAt,
      lastUsedAt: connectors.lastUsedAt,
    })
    .from(connectors)
    .where(and(eq(connectors.userId, userId), isNull(connectors.revokedAt)))
    .orderBy(desc(connectors.createdAt));
}
