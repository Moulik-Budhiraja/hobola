import { macRoute } from "~/server/mac";
import { finish } from "~/server/recordings";

/** The Mac kept the audio and its transcript, so the server deletes its copy. */
export const POST = macRoute(
  async (user, _request, { params }: { params: Promise<{ id: string }> }) =>
    finish(user, (await params).id),
);
