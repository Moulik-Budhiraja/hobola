import { NextResponse } from "next/server";

import { auth } from "~/server/auth";
import {
  findClient,
  issueCode,
  issuer,
  redirectBack,
  verifyRequest,
} from "~/server/oauth";
import { siteURL } from "~/server/site";

/**
 * The consent page's Allow or Cancel. The form carries a signed copy of the
 * request naming who saw it, so another site can't post an approval, and a
 * post from another origin is refused outright.
 */
export async function POST(request: Request) {
  const session = await auth();
  if (!session?.user) {
    return NextResponse.redirect(siteURL("/signin", request), 303);
  }
  const origin = request.headers.get("origin");
  if (
    origin &&
    origin !== issuer(request) &&
    origin !== issuer(request.headers)
  ) {
    return NextResponse.json({ error: "Wrong origin" }, { status: 403 });
  }
  const form = await request.formData();
  const signed = form.get("request");
  const approved = typeof signed === "string" ? verifyRequest(signed) : null;
  if (approved?.userId !== session.user.id) {
    return NextResponse.json(
      { error: "This request expired. Start connecting again." },
      { status: 400 },
    );
  }
  if (!(await findClient(approved.clientId))) {
    return NextResponse.json({ error: "Unknown app" }, { status: 400 });
  }
  const location =
    form.get("decision") === "allow"
      ? redirectBack(approved.redirectUri, {
          code: await issueCode(approved),
          state: approved.state,
        })
      : redirectBack(approved.redirectUri, {
          error: "access_denied",
          state: approved.state,
        });
  return new NextResponse(null, {
    status: 303,
    headers: { Location: location },
  });
}
