import { Sidebar } from "~/app/_components/Sidebar";
import { spacesFor } from "~/server/library";
import { requireUser } from "~/server/session";

export default async function AppLayout({
  children,
}: {
  children: React.ReactNode;
}) {
  const user = await requireUser();
  const spaces = await spacesFor(user.id);
  return (
    <div className="flex h-dvh flex-col md:flex-row">
      <div className="max-md:border-line shrink-0 max-md:max-h-[40dvh] max-md:border-b md:w-[240px]">
        <Sidebar spaces={spaces} user={user} />
      </div>
      <div className="min-h-0 min-w-0 flex-1 overflow-y-auto">{children}</div>
    </div>
  );
}
