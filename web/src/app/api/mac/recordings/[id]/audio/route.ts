import { macRoute } from "~/server/mac";
import { download } from "~/server/recordings";

export const GET = macRoute(
  async (user, _request, { params }: { params: Promise<{ id: string }> }) =>
    download(user, (await params).id),
);
