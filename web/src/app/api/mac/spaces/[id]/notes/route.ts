import { notesIn } from "~/server/library";
import { macRoute } from "~/server/mac";

export const GET = macRoute(
  async (user, _request, { params }: { params: Promise<{ id: string }> }) => {
    const { id } = await params;
    return notesIn(user.id, id);
  },
);
