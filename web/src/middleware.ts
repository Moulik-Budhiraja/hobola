import { NextResponse, type NextRequest } from "next/server";

/**
 * Sends people without a session cookie to sign in, keeping where they were
 * going. Pages still check the session itself; this only saves a round trip.
 */
export function middleware(request: NextRequest) {
  const hasSession =
    request.cookies.has("authjs.session-token") ||
    request.cookies.has("__Secure-authjs.session-token");
  if (hasSession) return NextResponse.next();
  const url = new URL("/signin", request.url);
  url.searchParams.set(
    "callbackUrl",
    request.nextUrl.pathname + request.nextUrl.search,
  );
  return NextResponse.redirect(url);
}

// Everything but sign-in, share links, the APIs (which check for themselves),
// the AI apps' endpoints (MCP, OAuth registration and tokens, and their
// metadata), the update feed and downloads, and the icons.
export const config = {
  matcher: [
    "/((?!api/|signin|s/|mcp|oauth/register|oauth/token|\\.well-known/|appcast.xml|releases/|_next/|favicon.ico|icon.svg|apple-icon.png|hobola.svg).*)",
  ],
};
