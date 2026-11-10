import { beaconKey } from "~/server/beacon";
import { macRoute } from "~/server/mac";

/** The key this account's Mac and iPhone make the Mac's Bluetooth beacon from. */
export const GET = macRoute(async (user) => ({
  key: await beaconKey(user.id),
}));
