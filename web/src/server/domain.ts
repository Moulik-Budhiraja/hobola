import { env } from "~/env";

/** One deployment has one sign-in policy. The address list stays on the server. */
export function accessPolicy(domain?: string, emails?: string) {
  const workspace = domain?.trim().toLowerCase();
  const addresses = new Set(
    emails
      ?.toLowerCase()
      .split(",")
      .map((s) => s.trim())
      .filter(Boolean),
  );

  function allowsEmail(email: string) {
    const address = email.toLowerCase();
    return workspace
      ? address.endsWith(`@${workspace}`)
      : addresses.has(address);
  }

  function allowsGoogle(profile?: {
    email?: unknown;
    email_verified?: unknown;
    hd?: unknown;
  }) {
    if (profile?.email_verified !== true || typeof profile.email !== "string")
      return false;
    // A matching email suffix alone doesn't prove Workspace membership.
    if (
      workspace &&
      (typeof profile.hd !== "string" || profile.hd.toLowerCase() !== workspace)
    )
      return false;
    return allowsEmail(profile.email);
  }

  return { workspace, allowsEmail, allowsGoogle };
}

export const access = accessPolicy(
  env.ALLOWED_EMAIL_DOMAIN,
  env.ALLOWED_EMAILS,
);
