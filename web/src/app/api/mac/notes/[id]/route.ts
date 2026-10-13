import { canRead, fail, noteDetail } from "~/server/library";
import { macRoute } from "~/server/mac";

export const GET = macRoute(
  async (user, _request, { params }: { params: Promise<{ id: string }> }) => {
    const { id } = await params;
    if (!(await canRead(user.id, id))) fail("NOT_FOUND", "No such note");
    return noteDetail(id);
  },
);
