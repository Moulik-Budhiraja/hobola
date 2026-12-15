import { createEnv } from "@t3-oss/env-nextjs";
import { z } from "zod";

export const env = createEnv({
  server: {
    AUTH_SECRET:
      process.env.NODE_ENV === "production"
        ? z.string()
        : z.string().optional(),
    AUTH_GOOGLE_ID: z.string(),
    AUTH_GOOGLE_SECRET: z.string(),
    ALLOWED_EMAIL_DOMAIN: z
      .string()
      .trim()
      .toLowerCase()
      .refine(
        (value) => z.string().email().safeParse(`user@${value}`).success,
        "Expected a Google Workspace domain",
      )
      .optional(),
    ALLOWED_EMAILS: z
      .string()
      .refine(
        (value) =>
          value
            .split(",")
            .every(
              (email) => z.string().email().safeParse(email.trim()).success,
            ),
        "Expected comma-separated Google account addresses",
      )
      .optional(),
    MAC_DOWNLOAD_URL: z.string().url().startsWith("https://").optional(),
    DATABASE_URL: z.string(),
    NODE_ENV: z
      .enum(["development", "test", "production"])
      .default("development"),
  },

  client: {},

  runtimeEnv: {
    AUTH_SECRET: process.env.AUTH_SECRET,
    AUTH_GOOGLE_ID: process.env.AUTH_GOOGLE_ID,
    AUTH_GOOGLE_SECRET: process.env.AUTH_GOOGLE_SECRET,
    ALLOWED_EMAIL_DOMAIN: process.env.ALLOWED_EMAIL_DOMAIN,
    ALLOWED_EMAILS: process.env.ALLOWED_EMAILS,
    MAC_DOWNLOAD_URL: process.env.MAC_DOWNLOAD_URL,
    DATABASE_URL: process.env.DATABASE_URL,
    NODE_ENV: process.env.NODE_ENV,
  },
  /** Docker builds set `SKIP_ENV_VALIDATION`, since secrets only exist at runtime. */
  skipValidation: !!process.env.SKIP_ENV_VALIDATION,
  emptyStringAsUndefined: true,
});

// Docker builds have no deployment settings. Validate again at server start.
if (
  typeof window === "undefined" &&
  !process.env.SKIP_ENV_VALIDATION &&
  Boolean(env.ALLOWED_EMAIL_DOMAIN) === Boolean(env.ALLOWED_EMAILS)
) {
  throw new Error("Set exactly one of ALLOWED_EMAIL_DOMAIN or ALLOWED_EMAILS");
}
