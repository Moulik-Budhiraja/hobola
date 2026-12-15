import { z } from "zod";

// Keep the sample identities separate from real accounts on the approved list.
// Check every address before either helper writes any rows.
export function devDomain(names: readonly string[]) {
  const domain = process.env.ALLOWED_EMAIL_DOMAIN?.trim().toLowerCase();
  const emails = process.env.ALLOWED_EMAILS?.toLowerCase();
  if (
    domain &&
    !emails &&
    z.string().email().safeParse(`dev@${domain}`).success
  )
    return domain;
  if (!domain && emails) {
    const approved = new Set(emails.split(",").map((email) => email.trim()));
    for (const email of approved) {
      if (!z.string().email().safeParse(email).success)
        throw new Error(
          "Expected comma-separated Google account addresses in ALLOWED_EMAILS.",
        );
    }
    const missing = names
      .map((name) => `${name}@example.org`)
      .filter((email) => !approved.has(email));
    if (missing.length)
      throw new Error(
        `These test accounts are missing from the local server's ALLOWED_EMAILS: ${missing.join(", ")}. Add them locally and restart the test server.`,
      );
    return "example.org";
  }
  throw new Error(
    "Set either ALLOWED_EMAIL_DOMAIN or ALLOWED_EMAILS for the local test server.",
  );
}
