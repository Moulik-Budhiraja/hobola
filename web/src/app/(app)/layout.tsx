import { QueryBoundary } from "~/app/_components/Boundary";
import { SearchProvider, SearchSwitch } from "~/app/_components/Search";
import { Sidebar } from "~/app/_components/Sidebar";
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
            <div className="flex h-dvh flex-col md:flex-row print:block print:h-auto">
              <div className="max-md:border-line shrink-0 max-md:max-h-[40dvh] max-md:border-b md:w-[240px] print:hidden">
                <Sidebar />
              </div>
              <SearchSwitch>
                <QueryBoundary>{children}</QueryBoundary>
              </SearchSwitch>
            </div>
          </SearchProvider>
        </ToastProvider>
      </ViewerProvider>
    </HydrateClient>
  );
}
