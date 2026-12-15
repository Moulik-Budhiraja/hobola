import "server-only";

import { createHash } from "node:crypto";
import { TRPCError } from "@trpc/server";
import { and, eq, isNull } from "drizzle-orm";
import { NextResponse } from "next/server";
import { ZodError } from "zod";

import { access } from "~/server/domain";
import { db } from "~/server/db";
import { type DeviceKind, devices, users } from "~/server/db/schema";
import { newToken } from "~/server/library";

// The Mac and iPhone apps call plain JSON routes under /api/mac and
// /api/recordings, and the website's tRPC API for everything people manage
// there, with a bearer token they got from /connect. Tokens are stored hashed.

export const tokenHash = (token: string) =>
  createHash("sha256").update(token).digest("hex");

export async function createDevice(
  userId: string,
  name: string,
  kind: DeviceKind = "mac",
) {
  const token = newToken() + newToken();
  await db.insert(devices).values({
    userId,
    name: name.slice(0, 120) || (kind === "phone" ? "iPhone" : "Mac"),
    kind,
    tokenHash: tokenHash(token),
  });
  return token;
}

export type MacUser = {
  id: string;
  name: string | null;
  email: string;
  image: string | null;
  /** The Mac or phone the token belongs to. */
  device: { id: string; name: string; kind: DeviceKind; home: boolean };
};

/** The account a device's bearer token belongs to, if it's still signed in. */
export async function deviceUser(headers: Headers): Promise<MacUser | null> {
  const header = headers.get("authorization") ?? "";
  const token = header.startsWith("Bearer ") ? header.slice(7).trim() : "";
  if (!token) return null;
  const [row] = await db
    .select({ device: devices, user: users })
    .from(devices)
    .innerJoin(users, eq(users.id, devices.userId))
    .where(
      and(eq(devices.tokenHash, tokenHash(token)), isNull(devices.revokedAt)),
    );
  if (!row || !access.allowsEmail(row.user.email)) return null;
  // At most one write a minute per device.
  const last = row.device.lastUsedAt?.getTime() ?? 0;
  if (Date.now() - last > 60_000) {
    await db
      .update(devices)
      .set({ lastUsedAt: new Date() })
      .where(eq(devices.id, row.device.id));
  }
  const { id, name, email, image } = row.user;
  const { kind, home } = row.device;
  return {
    id,
    name,
    email,
    image,
    device: { id: row.device.id, name: row.device.name, kind, home },
  };
}

const statusFor: Partial<Record<TRPCError["code"], number>> = {
  BAD_REQUEST: 400,
  UNAUTHORIZED: 401,
  FORBIDDEN: 403,
  NOT_FOUND: 404,
  CONFLICT: 409,
  PAYLOAD_TOO_LARGE: 413,
};

/**
 * Wraps a route handler: checks the token and turns errors into JSON. A
 * handler can return its own Response, such as a file.
 */
export function macRoute<C>(
  handler: (user: MacUser, request: Request, context: C) => Promise<unknown>,
) {
  return async (request: Request, context: C) => {
    try {
      const user = await deviceUser(request.headers);
      if (!user) {
        return NextResponse.json({ error: "Signed out" }, { status: 401 });
      }
      const result = await handler(user, request, context);
      if (result instanceof Response) return result;
      return NextResponse.json(result ?? { ok: true });
    } catch (error) {
      if (error instanceof TRPCError) {
        return NextResponse.json(
          { error: error.message },
          { status: statusFor[error.code] ?? 500 },
        );
      }
      if (error instanceof ZodError) {
        return NextResponse.json(
          { error: "Invalid request", issues: error.issues },
          { status: 400 },
        );
      }
      console.error(error);
      return NextResponse.json({ error: "Server error" }, { status: 500 });
    }
  };
}
