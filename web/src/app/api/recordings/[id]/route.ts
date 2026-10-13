import { macRoute } from "~/server/mac";
import { discard, saveUpload, uploadInput } from "~/server/recordings";

type Context = { params: Promise<{ id: string }> };

/**
 * A phone uploads one recording as the request body, with
 * `?startedAt=<ms>&durationSeconds=<s>`.
 */
export const PUT = macRoute(async (user, request, { params }: Context) => {
  const { id } = await params;
  const query = Object.fromEntries(new URL(request.url).searchParams);
  const input = uploadInput.parse({ ...query, id });
  return saveUpload(user, input, request.body);
});

export const DELETE = macRoute(async (user, _request, { params }: Context) => {
  const { id } = await params;
  await discard(user.id, id);
});
