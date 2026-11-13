// Writes a consistent copy of the database to the given path, even while the
// server is writing. Used for daily backups and before each deploy.
import { createClient } from "@libsql/client";

import nextEnv from "@next/env";
nextEnv.loadEnvConfig(process.cwd(), process.env.NODE_ENV !== "production");

const destination = process.argv[2];
const url = process.env.DATABASE_URL;
if (!destination || !url) {
  throw new Error(
    "Usage: DATABASE_URL=file:... node scripts/backup.ts <destination>",
  );
}
const client = createClient({ url });
await client.execute({ sql: "VACUUM INTO ?", args: [destination] });
client.close();
console.log(`Backed up to ${destination}`);
