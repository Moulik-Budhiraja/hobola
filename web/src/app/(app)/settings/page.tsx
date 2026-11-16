import { headers } from "next/headers";

import { AccountView } from "~/app/_components/Devices";
import { signOut } from "~/server/auth";
import { mcpResource } from "~/server/oauth";
import { api, HydrateClient } from "~/trpc/server";

export const metadata = { title: "Account" };

export default async function SettingsPage() {
  void api.devices.list.prefetch();
  void api.connectors.list.prefetch();
  const connectorUrl = mcpResource(await headers());
  return (
    <HydrateClient>
      <AccountView
        connectorUrl={connectorUrl}
        signOut={
          <form
            action={async () => {
              "use server";
              await signOut({ redirectTo: "/signin" });
            }}
          >
            <button className="border-line bg-bg hover:bg-fill h-7 rounded-md border px-2.5">
              Sign Out
            </button>
          </form>
        }
      />
    </HydrateClient>
  );
}
