// Local testing only: a server on a throwaway, seeded database for the test
// scripts to call the way the Mac and iPhone do, with device tokens.
import { createClient, type Client } from "@libsql/client";
import { spawn, spawnSync } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { seed, type Seeded } from "./seed";

export type Server = { base: string; seeded: Seeded; database: Client };

/**
 * Runs the tests against a fresh server, or against one already running when
 * BASE_URL and DATABASE_URL name it and its empty, migrated database.
 */
export async function withServer(
  run: (server: Server) => Promise<void>,
  approvedEmails?: string,
) {
  let base = process.env.BASE_URL;
  let url = process.env.BASE_URL ? process.env.DATABASE_URL : undefined;
  let folder: string | undefined;
  let stop = () => undefined as void;
  if (!base || !url) {
    folder = mkdtempSync(join(tmpdir(), "hobola-test-"));
    url = `file:${join(folder, "test.sqlite")}`;
    const port = 3900 + Math.floor(Math.random() * 90);
    base = `http://localhost:${port}`;
    const env = {
      ...process.env,
      DATABASE_URL: url,
      AUTH_URL: base,
      ALLOWED_EMAIL_DOMAIN: approvedEmails ? "" : "example.org",
      ALLOWED_EMAILS: approvedEmails ?? "",
      AUTH_SECRET: "test",
      AUTH_GOOGLE_ID: "test",
      AUTH_GOOGLE_SECRET: "test",
    };
    const migrated = spawnSync("bun", ["scripts/migrate.ts"], { env });
    if (migrated.status !== 0) throw new Error(migrated.stderr.toString());
    const server = spawn(
      "bunx",
      ["next", "dev", "-H", "localhost", "-p", String(port)],
      {
        env,
        stdio: "ignore",
        detached: true,
      },
    );
    stop = () => {
      try {
        process.kill(-server.pid!, "SIGTERM");
      } catch {}
    };
  }
  const database = createClient({ url });
  try {
    for (let tries = 0; ; tries++) {
      const up = await fetch(`${base}/api/health`).then(
        (r) => r.ok,
        () => false,
      );
      if (up) break;
      if (tries > 120) throw new Error(`No server at ${base}`);
      await new Promise((resolve) => setTimeout(resolve, 500));
    }
    const seeded = await seed(database);
    await run({ base, seeded, database });
  } finally {
    database.close();
    stop();
    if (folder) rmSync(folder, { recursive: true, force: true });
  }
}

type Reply<T> = { status: number; data: T; code: string | undefined };

async function reply<T>(response: Response): Promise<Reply<T>> {
  const body = (await response.json()) as {
    result?: { data?: { json?: T } };
    error?: { json?: { data?: { code?: string } } };
  };
  return {
    status: response.status,
    data: body.result?.data?.json as T,
    code: body.error?.json?.data?.code,
  };
}

/** A tRPC query, signed in with a device token the way the apps are. */
export async function query<T>(
  base: string,
  token: string | null,
  path: string,
  input?: unknown,
) {
  const search =
    input === undefined
      ? ""
      : `?input=${encodeURIComponent(JSON.stringify({ json: input }))}`;
  return reply<T>(
    await fetch(`${base}/api/trpc/${path}${search}`, {
      headers: token ? { authorization: `Bearer ${token}` } : {},
    }),
  );
}

export async function mutate<T>(
  base: string,
  token: string | null,
  path: string,
  input: unknown,
) {
  return reply<T>(
    await fetch(`${base}/api/trpc/${path}`, {
      method: "POST",
      headers: {
        "content-type": "application/json",
        ...(token ? { authorization: `Bearer ${token}` } : {}),
      },
      body: JSON.stringify({ json: input }),
    }),
  );
}

let failures = 0;
let checks = 0;

export function check(what: string, passed: boolean, detail?: unknown) {
  checks += 1;
  if (passed) {
    console.log(`  ok    ${what}`);
  } else {
    failures += 1;
    console.log(`  FAIL  ${what}`, detail === undefined ? "" : detail);
  }
}

/** Prints the count and sets the exit code. */
export function finish() {
  console.log(`\n${checks - failures} of ${checks} checks passed`);
  if (failures > 0) process.exitCode = 1;
}
