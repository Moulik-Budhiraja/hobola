import { sql } from "drizzle-orm";
import { NextResponse } from "next/server";

import { db } from "~/server/db";

export const dynamic = "force-dynamic";

export async function GET() {
  await db.run(sql`select 1`);
  return NextResponse.json({
    ok: true,
    version: process.env.APP_VERSION ?? null,
  });
}
