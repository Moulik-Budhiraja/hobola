import { dehydrate, HydrationBoundary } from "@tanstack/react-query";
import { cookies } from "next/headers";

import { QueryBoundary } from "~/app/_components/Boundary";
import { collapsedCookie, parseCollapsed } from "~/app/_components/folders";
import { SearchProvider } from "~/app/_components/Search";
import { Shell } from "~/app/_components/Shell";
import { ToastProvider } from "~/app/_components/Toast";
import { ViewerProvider } from "~/app/_components/Viewer";
import { requireUser } from "~/server/session";
import { api, getQueryClient } from "~/trpc/server";

/**
 * The signed-in app. Pages read from the browser's cache, which the server
 * fills as it renders, so moving between pages doesn't wait on the server.
 */
export default async function AppLayout({
  children,
}: {
  children: React.ReactNode;
}) {
  const user = await requireUser();
  // The sidebar renders on the server with these, so they're waited for.
  await Promise.all([api.spaces.list.prefetch(), api.notes.count.prefetch()]);
  const collapsed = parseCollapsed(
    (await cookies()).get(collapsedCookie)?.value,
  );
  // Only what's above was waited for. The page's own queries go with the
  // page, so one the server refuses isn't sent along from here unsettled.
  const state = dehydrate(getQueryClient(), {
    shouldDehydrateQuery: (query) => query.state.status === "success",
  });
  return (
    <HydrationBoundary state={state}>
      <ViewerProvider viewer={user}>
        <ToastProvider>
          <SearchProvider>
            <Shell collapsed={collapsed}>
              <QueryBoundary>{children}</QueryBoundary>
            </Shell>
          </SearchProvider>
        </ToastProvider>
      </ViewerProvider>
    </HydrationBoundary>
  );
}
