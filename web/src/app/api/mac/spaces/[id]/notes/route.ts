import { notesIn, requireRole } from "~/server/library";
import { macRoute } from "~/server/mac";

export const GET = macRoute(
  async (user, _request, { params }: { params: Promise<{ id: string }> }) => {
    const { id } = await params;
    await requireRole(user.id, id);
    return notesIn(id);
  },
);
