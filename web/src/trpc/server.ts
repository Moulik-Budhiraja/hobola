import "server-only";

import { createHydrationHelpers } from "@trpc/react-query/rsc";
import { TRPCError } from "@trpc/server";
import { headers } from "next/headers";
import { cache } from "react";

import { createCaller, type AppRouter } from "~/server/api/root";
import { createTRPCContext } from "~/server/api/trpc";
import { createQueryClient } from "./query-client";

/**
 * This wraps the `createTRPCContext` helper and provides the required context for the tRPC API when
 * handling a tRPC call from a React Server Component.
 */
const createContext = cache(async () => {
  const heads = new Headers(await headers());
  heads.set("x-trpc-source", "rsc");

  return createTRPCContext({
    headers: heads,
  });
});

export const getQueryClient = cache(createQueryClient);
const caller = createCaller(createContext);

export const { trpc: api, HydrateClient } = createHydrationHelpers<AppRouter>(
  caller,
  getQueryClient,
);

/**
 * Whether a prefetch this request awaited was refused because the thing
 * isn't there for this person. A refused prefetch isn't sent to the browser,
 * so the page can say so itself rather than leave the browser a failed
 * request it can't tell from a dropped connection.
 */
export function refused() {
  return getQueryClient()
    .getQueryCache()
    .getAll()
    .some(
      (query) =>
        query.state.error instanceof TRPCError &&
        ["NOT_FOUND", "FORBIDDEN"].includes(query.state.error.code),
    );
}
