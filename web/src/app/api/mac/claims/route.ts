import { claimsFor } from "~/server/library";
import { macRoute } from "~/server/mac";

/** People who said "That's me" in this person's notes. */
export const GET = macRoute((user) => claimsFor(user.id));
