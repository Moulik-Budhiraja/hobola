import "server-only";

import { corsJson, issuer, mcpResource } from "~/server/oauth";

/** RFC 9728: where /mcp's tokens come from. */
export function protectedResourceMetadata(request: Request) {
  return corsJson({
    resource: mcpResource(request),
    authorization_servers: [issuer(request)],
    bearer_methods_supported: ["header"],
    resource_name: "Hobola",
  });
}

/** RFC 8414: how apps register, sign people in and get tokens. */
export function authorizationServerMetadata(request: Request) {
  const site = issuer(request);
  return corsJson({
    issuer: site,
    authorization_endpoint: `${site}/oauth/authorize`,
    token_endpoint: `${site}/oauth/token`,
    registration_endpoint: `${site}/oauth/register`,
    response_types_supported: ["code"],
    response_modes_supported: ["query"],
    grant_types_supported: ["authorization_code", "refresh_token"],
    token_endpoint_auth_methods_supported: ["none"],
    code_challenge_methods_supported: ["S256"],
    scopes_supported: [],
  });
}
