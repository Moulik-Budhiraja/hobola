import { AccountView } from "~/app/_components/Devices";
import { signOut } from "~/server/auth";
import { api, HydrateClient } from "~/trpc/server";

export const metadata = { title: "Account" };

export default function SettingsPage() {
  void api.devices.list.prefetch();
  return (
    <HydrateClient>
      <AccountView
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
