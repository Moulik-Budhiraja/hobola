import { QueryBoundary } from "~/app/_components/Boundary";
import { SearchProvider } from "~/app/_components/Search";
import { Shell } from "~/app/_components/Shell";
import { ToastProvider } from "~/app/_components/Toast";
import { ViewerProvider } from "~/app/_components/Viewer";
import { requireUser } from "~/server/session";
import { api, HydrateClient } from "~/trpc/server";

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
  return (
    <HydrateClient>
      <ViewerProvider viewer={user}>
        <ToastProvider>
          <SearchProvider>
            <Shell>
              <QueryBoundary>{children}</QueryBoundary>
            </Shell>
          </SearchProvider>
        </ToastProvider>
      </ViewerProvider>
    </HydrateClient>
  );
}
