import "server-only";

import { createHash } from "node:crypto";
import { TRPCError } from "@trpc/server";
import { and, eq, isNull } from "drizzle-orm";
import { NextResponse } from "next/server";
import { ZodError } from "zod";

import { db } from "~/server/db";
import { devices, users } from "~/server/db/schema";
import { newToken } from "~/server/library";

// The Mac app calls plain JSON routes under /api/mac, and the website's tRPC
// API for everything people manage there, with a bearer token it got from
// /connect. Tokens are stored hashed.

export const tokenHash = (token: string) =>
  createHash("sha256").update(token).digest("hex");

export async function createDevice(userId: string, name: string) {
  const token = newToken() + newToken();
  await db.insert(devices).values({
    userId,
    name: name.slice(0, 120) || "Mac",
    tokenHash: tokenHash(token),
  });
  return token;
}

export type MacUser = {
  id: string;
  name: string | null;
  email: string;
  image: string | null;
};

/** The account a Mac's bearer token belongs to, if it's still signed in. */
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
  if (!row) return null;
  // At most one write a minute per device.
  const last = row.device.lastUsedAt?.getTime() ?? 0;
  if (Date.now() - last > 60_000) {
    await db
      .update(devices)
      .set({ lastUsedAt: new Date() })
      .where(eq(devices.id, row.device.id));
  }
  const { id, name, email, image } = row.user;
  return { id, name, email, image };
}

const statusFor: Partial<Record<TRPCError["code"], number>> = {
  BAD_REQUEST: 400,
  UNAUTHORIZED: 401,
  FORBIDDEN: 403,
  NOT_FOUND: 404,
  CONFLICT: 409,
};

/** Wraps a route handler: checks the token and turns errors into JSON. */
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
