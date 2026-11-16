import {
  corsJson,
  exchangeCode,
  isOurResource,
  oauthError,
  preflight,
  refreshTokens,
} from "~/server/oauth";

export const dynamic = "force-dynamic";

/** Form fields, or JSON from clients that send that instead. */
async function fields(request: Request) {
  const out = new Map<string, string>();
  const type = request.headers.get("content-type") ?? "";
  if (type.includes("application/json")) {
    const body = (await request.json().catch(() => null)) as Record<
      string,
      unknown
    > | null;
    for (const [key, value] of Object.entries(body ?? {})) {
      if (typeof value === "string") out.set(key, value);
    }
  } else {
    const body = new URLSearchParams(await request.text());
    for (const [key, value] of body) out.set(key, value);
  }
  // A client that sends its id with HTTP Basic, and an empty secret.
  const basic = request.headers.get("authorization");
  if (!out.get("client_id") && basic?.startsWith("Basic ")) {
    const decoded = Buffer.from(basic.slice(6), "base64").toString();
    const id = decodeURIComponent(decoded.split(":")[0] ?? "");
    if (id) out.set("client_id", id);
  }
  return out;
}

export async function POST(request: Request) {
  if (Number(request.headers.get("content-length") ?? 0) > 20_000) {
    return oauthError("invalid_request", "Too large");
  }
  const form = await fields(request);
  const get = (key: string) => form.get(key) ?? "";
  const clientId = get("client_id");
  if (!clientId)
    return oauthError("invalid_client", "client_id is missing", 401);
  const resource = form.get("resource");
  if (resource !== undefined && !isOurResource(resource, request)) {
    return oauthError("invalid_target", "Tokens here are only for /mcp");
  }
  const grantType = get("grant_type");
  let grant;
  if (grantType === "authorization_code") {
    for (const key of ["code", "redirect_uri", "code_verifier"]) {
      if (!get(key)) return oauthError("invalid_request", `${key} is missing`);
    }
    grant = await exchangeCode({
      code: get("code"),
      clientId,
      redirectUri: get("redirect_uri"),
      verifier: get("code_verifier"),
    });
  } else if (grantType === "refresh_token") {
    if (!get("refresh_token")) {
      return oauthError("invalid_request", "refresh_token is missing");
    }
    grant = await refreshTokens({
      refreshToken: get("refresh_token"),
      clientId,
    });
  } else {
    return oauthError(
      "unsupported_grant_type",
      "Use authorization_code or refresh_token",
    );
  }
  if (!grant.ok) return oauthError(grant.error, grant.description);
  return corsJson(grant.tokens, 200, { Pragma: "no-cache" });
}

export const OPTIONS = preflight;
