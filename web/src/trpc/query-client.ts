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
