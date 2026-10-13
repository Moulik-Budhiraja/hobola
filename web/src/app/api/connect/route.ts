import { NextResponse } from "next/server";

import { auth } from "~/server/auth";
import { createDevice } from "~/server/mac";
import { siteURL } from "~/server/site";

/** Makes a token for the Mac or iPhone that opened /connect and hands it back through hobola://auth. */
export async function POST(request: Request) {
  const session = await auth();
  if (!session?.user)
    return NextResponse.redirect(siteURL("/signin", request), 303);
  const form = await request.formData();
  const field = (key: string) => {
    const value = form.get(key);
    return typeof value === "string" ? value : "";
  };
  const state = field("state");
  const kind = field("kind") === "phone" ? "phone" : "mac";
  const name = field("name") || (kind === "phone" ? "iPhone" : "Mac");
  if (!/^[A-Za-z0-9_-]{8,64}$/.test(state)) {
    return NextResponse.json({ error: "Invalid request" }, { status: 400 });
  }
  const token = await createDevice(session.user.id, name, kind);
  const url = `hobola://auth?${new URLSearchParams({ token, state }).toString()}`;
  return new NextResponse(null, { status: 303, headers: { Location: url } });
}
