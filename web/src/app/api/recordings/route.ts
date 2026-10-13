import { macRoute } from "~/server/mac";
import { recordingStatus } from "~/server/recordings";

/** This person's recent phone recordings and where each one is. */
export const GET = macRoute(async (user) => recordingStatus(user.id));
