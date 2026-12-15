// bun scripts/test-dev-accounts.ts
import { createClient } from "@libsql/client";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const folder = mkdtempSync(join(tmpdir(), "hobola-accounts-"));
const url = `file:${join(folder, "test.sqlite")}`;
const db = createClient({ url });
function run(script: string, emails: string, domain = "") {
  return spawnSync("bun", [`scripts/${script}.ts`], {
    env: {
      ...process.env,
      DATABASE_URL: url,
      ALLOWED_EMAIL_DOMAIN: domain,
      ALLOWED_EMAILS: emails,
    },
    encoding: "utf8",
  });
}

try {
  assert.equal(run("migrate", "").status, 0);
  for (const script of ["dev-devices", "dev-seed"]) {
    const rejected = run(script, "ana@example.org,ben@example.org");
    assert.notEqual(rejected.status, 0);
    assert.match(rejected.stderr, /missing from .*ALLOWED_EMAILS/);
    assert.equal(rejected.stdout, "");
  }
  assert.equal((await db.execute("SELECT * FROM hobola_user")).rows.length, 0);

  const approved =
    "DEV@example.org, ana@example.org, ben@example.org, cara@example.org, dan@example.org";
  for (const script of ["dev-devices", "dev-seed"]) {
    const result = run(script, approved);
    assert.equal(result.status, 0, result.stderr);
  }
  const users = await db.execute(
    "SELECT email FROM hobola_user ORDER BY email",
  );
  assert.deepEqual(
    users.rows.map((row) => row.email),
    approved.toLowerCase().split(", ").sort(),
  );
  const changed = run("dev-devices", "", "elsewhere.example");
  assert.notEqual(changed.status, 0);
  assert.match(changed.stderr, /different domain/);
  assert.equal(changed.stdout, "");
  assert.equal(
    (await db.execute("SELECT id FROM hobola_device")).rows.length,
    11,
  );
  assert.equal(
    (await db.execute("SELECT userId FROM hobola_session")).rows.length,
    4,
  );
  console.log("Development account checks passed");
} finally {
  db.close();
  rmSync(folder, { recursive: true, force: true });
}
