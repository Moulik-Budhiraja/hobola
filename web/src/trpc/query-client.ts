import {
  defaultShouldDehydrateQuery,
  QueryCache,
  QueryClient,
} from "@tanstack/react-query";
import { TRPCClientError } from "@trpc/client";
import SuperJSON from "superjson";

export const createQueryClient = () =>
  new QueryClient({
    queryCache: new QueryCache({
      // A session that ran out mid-visit goes back to sign in.
      onError: (error) => {
        if (
          typeof window !== "undefined" &&
          error instanceof TRPCClientError &&
          (error.data as { code?: string } | undefined)?.code === "UNAUTHORIZED"
        ) {
          window.location.assign(
            `/signin?callbackUrl=${encodeURIComponent(location.pathname)}`,
          );
        }
      },
    }),
    defaultOptions: {
      queries: {
        // Pages show what's cached straight away and refresh behind it.
        staleTime: 60 * 1000,
        retry: (count, error) =>
          !(
            error instanceof TRPCClientError &&
            ["NOT_FOUND", "UNAUTHORIZED", "FORBIDDEN"].includes(
              (error.data as { code?: string } | undefined)?.code ?? "",
            )
          ) && count < 2,
      },
      // A change made offline fails at once, so it's rolled back and the
      // toast says so, rather than looking done while it waits for a
      // connection that may never come back to this tab.
      mutations: { networkMode: "always" },
      dehydrate: {
        serializeData: SuperJSON.serialize,
        shouldDehydrateQuery: (query) =>
          defaultShouldDehydrateQuery(query) ||
          query.state.status === "pending",
      },
      hydrate: {
        deserializeData: SuperJSON.deserialize,
      },
    },
  });
