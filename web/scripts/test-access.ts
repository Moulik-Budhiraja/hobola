// bun scripts/test-access.ts
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mutate, withServer } from "./harness";

const settings = {
  AUTH_SECRET: "test",
  AUTH_GOOGLE_ID: "test",
  AUTH_GOOGLE_SECRET: "test",
  DATABASE_URL: "file::memory:",
  ALLOWED_EMAIL_DOMAIN: " Orbit.Example ",
  ALLOWED_EMAILS: "",
};
Object.assign(process.env, settings);
delete process.env.SKIP_ENV_VALIDATION;
delete process.env.BASE_URL;

const { access, accessPolicy } = await import("~/server/domain");
const verified = { email: "Ana@orbit.example", email_verified: true };
assert.equal(access.workspace, "orbit.example");
assert(access.allowsGoogle({ ...verified, hd: "ORBIT.example" }));
assert(!access.allowsGoogle(verified));
assert(!access.allowsGoogle({ ...verified, hd: "other.example" }));
assert(
  !access.allowsGoogle({
    ...verified,
    hd: "orbit.example",
    email_verified: false,
  }),
);
assert(
  !access.allowsGoogle({
    ...verified,
    hd: "orbit.example",
    email: "ana@notorbit.example",
  }),
);
assert(!access.allowsEmail("ana@sub.orbit.example"));
assert(!accessPolicy().allowsGoogle(verified));

const listed = accessPolicy(undefined, "ana@Orbit.example, BEN@gmail.com");
assert(listed.allowsGoogle(verified));
assert(listed.allowsGoogle({ ...verified, email: "ben@gmail.com" }));
assert(!listed.allowsGoogle({ ...verified, email_verified: false }));
assert(!listed.allowsGoogle({ ...verified, email: "other@orbit.example" }));

function validSettings(domain: string, emails: string) {
  return (
    spawnSync("node", ["src/env.js"], {
      env: {
        ...process.env,
        ALLOWED_EMAIL_DOMAIN: domain,
        ALLOWED_EMAILS: emails,
      },
    }).status === 0
  );
}
assert(validSettings("orbit.example", ""));
assert(validSettings("", "ana@example.org, ben@gmail.com"));
assert(!validSettings("", ""));
assert(!validSettings("*", ""));
assert(!validSettings("", "ana@example.org,"));
assert(!validSettings("orbit.example", "ana@example.org"));

await withServer(async ({ base, seeded }) => {
  const { ana, ben } = seeded.users;
  for (const user of [ana, ben]) {
    const allowed = user === ana;
    const session = await fetch(`${base}/api/auth/session`, {
      headers: { cookie: `authjs.session-token=${user.session}` },
    });
    assert.equal(session.status, 200);
    assert.equal(Boolean(await session.json()), allowed);
    for (const token of [user.token, user.phoneToken]) {
      const me = await fetch(`${base}/api/mac/me`, {
        headers: { authorization: `Bearer ${token}` },
      });
      assert.equal(me.status, allowed ? 200 : 401);
    }
  }
  const invite = (email: string) =>
    mutate(base, ana.token, "spaces.invite", {
      id: seeded.spaces.product,
      email,
    });
  assert.equal((await invite("New@Elsewhere.example")).status, 200);
  assert.equal((await invite("other@example.org")).code, "BAD_REQUEST");
}, "ana@example.org, new@elsewhere.example");
console.log("Sign-in, session, device and invitation checks passed");
