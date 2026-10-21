// Applies the migrations in ./drizzle. Run before each server start.
import { createClient } from "@libsql/client";
import { drizzle } from "drizzle-orm/libsql";
import { migrate } from "drizzle-orm/libsql/migrator";

import nextEnv from "@next/env";
nextEnv.loadEnvConfig(process.cwd(), process.env.NODE_ENV !== "production");

const url = process.env.DATABASE_URL;
if (!url) throw new Error("DATABASE_URL is not set");
const client = createClient({ url });
// WAL lets the old and new server read while one of them writes during a deploy.
await client.execute("PRAGMA journal_mode = WAL");
await migrate(drizzle(client), { migrationsFolder: "./drizzle" });
console.log("Migrations applied");
client.close();
