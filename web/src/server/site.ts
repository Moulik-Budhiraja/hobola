import "server-only";

/** An absolute URL on this site. Behind the proxy the request's own URL says http, so AUTH_URL wins. */
export function siteURL(path: string, request?: Request) {
  const base =
    process.env.AUTH_URL ??
    (request ? new URL(request.url).origin : "http://localhost:3000");
  return new URL(path, base).toString();
}
