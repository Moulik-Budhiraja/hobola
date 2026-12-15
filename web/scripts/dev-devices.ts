// Local testing only: makes an account with two Macs and an iPhone, and
// prints their tokens. `bun scripts/dev-devices.ts`
import { createClient } from "@libsql/client";
import { createHash, randomBytes } from "node:crypto";

const url = process.env.DATABASE_URL ?? "file:./db.sqlite";
const client = createClient({ url });
const hash = (t: string) => createHash("sha256").update(t).digest("hex");
const userId = "dev-user";
const domain =
  process.env.ALLOWED_EMAIL_DOMAIN?.trim().toLowerCase() || "example.org";
await client.execute({
  sql: "INSERT OR IGNORE INTO hobola_user (id, name, email) VALUES (?, ?, ?)",
  args: [userId, "Dev User", `dev@${domain}`],
});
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
