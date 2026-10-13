import { env } from "~/env";

/** The Workspace domain allowed to sign in. Read here so a missing variable can't open it up or lock everyone out. */
export const allowedDomain = env.ALLOWED_EMAIL_DOMAIN ?? "proletic.co";
