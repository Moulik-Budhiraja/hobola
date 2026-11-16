import {
  corsJson,
  oauthError,
  preflight,
  registerClient,
  registrationAllowed,
  validRedirectUri,
} from "~/server/oauth";

export const dynamic = "force-dynamic";

/** Dynamic client registration (RFC 7591) for public clients that use PKCE. */
export async function POST(request: Request) {
  if (Number(request.headers.get("content-length") ?? 0) > 20_000) {
    return oauthError("invalid_client_metadata", "Too large");
  }
  let body: Record<string, unknown>;
  try {
    const parsed: unknown = await request.json();
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
      throw new Error();
    }
    body = parsed as Record<string, unknown>;
  } catch {
    return oauthError("invalid_client_metadata", "Expected a JSON object");
  }
  const redirectUris = body.redirect_uris;
  if (
    !Array.isArray(redirectUris) ||
    redirectUris.length === 0 ||
    redirectUris.length > 10 ||
    !redirectUris.every((u) => typeof u === "string" && validRedirectUri(u))
  ) {
    return oauthError(
      "invalid_redirect_uri",
      "redirect_uris must be 1 to 10 https URLs, or http URLs on localhost or 127.0.0.1",
    );
  }
  const grantTypes = body.grant_types ?? ["authorization_code"];
  if (
    !Array.isArray(grantTypes) ||
    !grantTypes.every(
      (g) => g === "authorization_code" || g === "refresh_token",
    )
  ) {
    return oauthError(
      "invalid_client_metadata",
      "Only authorization_code and refresh_token grants are supported",
    );
  }
  const responseTypes = body.response_types ?? ["code"];
  if (
    !Array.isArray(responseTypes) ||
    !responseTypes.every((r) => r === "code")
  ) {
    return oauthError("invalid_client_metadata", "Only code is supported");
  }
  if (!registrationAllowed(request)) {
    return oauthError(
      "invalid_client_metadata",
      "Too many registrations, try again later",
      429,
    );
  }
  const name =
    typeof body.client_name === "string" && body.client_name.trim()
      ? body.client_name.trim().replace(/\s+/g, " ").slice(0, 60)
      : "AI app";
  const clientId = await registerClient(name, redirectUris as string[]);
  return corsJson(
    {
      client_id: clientId,
      client_id_issued_at: Math.floor(Date.now() / 1000),
      client_name: name,
      redirect_uris: redirectUris,
      grant_types: ["authorization_code", "refresh_token"],
      response_types: ["code"],
      // Every client is public and proves itself with PKCE, whatever it asked for.
      token_endpoint_auth_method: "none",
    },
    201,
  );
}

export const OPTIONS = preflight;
