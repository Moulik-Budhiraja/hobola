// Local testing only: makes an account with two Macs and an iPhone, and
// prints their tokens. `bun scripts/dev-devices.ts`
import { createClient } from "@libsql/client";
import { createHash, randomBytes } from "node:crypto";

import { devDomain } from "./dev-domain";

const email = `dev@${devDomain(["dev"])}`;
const url = process.env.DATABASE_URL ?? "file:./db.sqlite";
const client = createClient({ url });
const hash = (t: string) => createHash("sha256").update(t).digest("hex");
const userId = "dev-user";
await client.execute({
  sql: "INSERT OR IGNORE INTO hobola_user (id, name, email) VALUES (?, ?, ?)",
  args: [userId, "Dev User", email],
});
const existing = await client.execute({
  sql: "SELECT email FROM hobola_user WHERE id = ?",
  args: [userId],
});
if (String(existing.rows[0]?.email).toLowerCase() !== email) {
  client.close();
  throw new Error(
    "The existing dev-user belongs to a different domain. Use a fresh test database or restore the previous test domain.",
  );
}
const tokens: Record<string, string> = {};
for (const [name, kind] of [
  ["Dev Mac", "mac"],
  ["Other Mac", "mac"],
  ["Dev iPhone", "phone"],
] as const) {
  const token = randomBytes(36).toString("base64url");
  await client.execute({
    sql: "INSERT INTO hobola_device (id, userId, name, kind, tokenHash, createdAt) VALUES (?, ?, ?, ?, ?, ?)",
    args: [
      crypto.randomUUID(),
      userId,
      name,
      kind,
      hash(token),
      Math.floor(Date.now() / 1000),
    ],
  });
  tokens[name] = token;
}
console.log(JSON.stringify(tokens));
client.close();
