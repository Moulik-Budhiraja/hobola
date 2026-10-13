import { Devices } from "~/app/_components/Devices";
import { Page } from "~/app/_components/Page";
import { signOut } from "~/server/auth";
import { requireUser } from "~/server/session";

export const metadata = { title: "Account" };

export default async function SettingsPage() {
  const user = await requireUser("/settings");
  return (
    <Page
      title={user.name}
      actions={
        <form
          action={async () => {
            "use server";
            await signOut({ redirectTo: "/signin" });
          }}
        >
          <button className="text-text-2 hover:text-text">Sign out</button>
        </form>
      }
    >
      <p className="text-text-2 -mt-6 mb-8">{user.email}</p>
      <h2 className="mb-2 text-[13px] font-semibold">Macs</h2>
      <Devices />
    </Page>
  );
}
