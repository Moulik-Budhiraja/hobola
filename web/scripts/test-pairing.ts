// bun scripts/test-pairing.ts
import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { withServer } from "./harness";

const installer = "https://publisher.example.org/releases/latest";
const folder = mkdtempSync(join(tmpdir(), "hobola-releases-"));
delete process.env.BASE_URL;
process.env.RELEASES_DIR = folder;
process.env.MAC_DOWNLOAD_URL = installer;

try {
  await withServer(async ({ base, seeded }) => {
    const headers = {
      cookie: `authjs.session-token=${seeded.users.ana.session}`,
    };
    const download = async () =>
      (await fetch(`${base}/download`, { headers })).text();
    const page = await download();
    assert(page.includes(`href="${installer}"`));
    assert(page.includes(base));
    const latest = `${base}/releases/latest`;
    assert.equal((await fetch(latest)).status, 404);

    // The publisher can ship a new version without changing anyone's link.
    mkdirSync(join(folder, "releases"));
    const item = (build: number) =>
      `<item><sparkle:version>${build}</sparkle:version><enclosure url="${base}/releases/${build}.dmg" /></item>`;
    writeFileSync(
      join(folder, "appcast.xml"),
      `<rss><channel>${item(2)}${item(1)}</channel></rss>`,
    );
    writeFileSync(join(folder, "releases", "2.dmg"), "second build");
    assert.equal(await (await fetch(latest)).text(), "second build");
    assert((await download()).includes('href="/releases/2.dmg"'));

    const state = "test-account-connection";
    const response = await fetch(`${base}/api/connect`, {
      method: "POST",
      headers,
      redirect: "manual",
      body: new URLSearchParams({ state, name: "Test Mac", kind: "mac" }),
    });
    assert.equal(response.status, 303);
    const callback = new URL(response.headers.get("location")!);
    assert.equal(callback.protocol, "hobola:");
    assert.equal(callback.host, "auth");
    assert.equal(callback.searchParams.get("state"), state);
    const token = callback.searchParams.get("token");
    assert(token);
    const me = await fetch(`${base}/api/mac/me`, {
      headers: { authorization: `Bearer ${token}` },
    });
    assert.equal(me.status, 200);
    const { user } = (await me.json()) as { user: { id: string } };
    assert.equal(user.id, seeded.users.ana.id);
  });
  console.log("Mac downloads and account pairing passed");
} finally {
  rmSync(folder, { recursive: true, force: true });
}
