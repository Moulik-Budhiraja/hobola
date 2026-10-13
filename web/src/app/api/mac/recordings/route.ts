import { macRoute } from "~/server/mac";
import { inbox } from "~/server/recordings";

/** Phone recordings for the home Mac to transcribe. Other Macs get none. */
export const GET = macRoute(async (user) => inbox(user));
