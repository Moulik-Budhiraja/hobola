"use client";

import { Laptop, Smartphone, UserRound } from "lucide-react";

import { api } from "~/trpc/react";

import { initial } from "./format";
import { Page } from "./Page";
import { useToast } from "./Toast";
import { Icon, nameHue, PageHeader } from "./ui";
import { useViewer } from "./Viewer";
import { When } from "./When";

/** The account, and the Macs and iPhones signed in to it, grouped like the Mac's Settings. */
export function AccountView({ signOut }: { signOut: React.ReactNode }) {
  const viewer = useViewer();
  return (
    <Page>
      <PageHeader icon={UserRound} title="Account" />
      <div className="mx-auto mt-12 flex max-w-[520px] flex-col gap-8">
        <Group title="Signed in as">
          <div className="flex min-h-14 items-center gap-3 px-3 py-2">
            <span
              className="flex size-8 shrink-0 items-center justify-center rounded-full text-[13px] font-semibold text-white"
              style={{ background: nameHue(viewer.name) }}
            >
              {initial(viewer.name)}
            </span>
            <span className="min-w-0 flex-1">
              <span className="block truncate font-semibold">
                {viewer.name}
              </span>
              <span className="text-text-2 block truncate text-[12px]">
                {viewer.email}
              </span>
            </span>
            {signOut}
          </div>
        </Group>
        <Group title="Macs">
          <Devices kind="mac" />
        </Group>
        <Group title="iPhones">
          <Devices kind="phone" />
        </Group>
      </div>
    </Page>
  );
}

function Group({
  title,
  children,
}: {
  title: string;
  children: React.ReactNode;
}) {
  return (
    <section>
      <h2 className="text-text-2 mb-1.5 px-3 font-semibold">{title}</h2>
      <div className="bg-card divide-line flex flex-col divide-y rounded-[10px]">
        {children}
      </div>
    </section>
  );
}

function Devices({ kind }: { kind: "mac" | "phone" }) {
  const utils = api.useUtils();
  const toast = useToast();
  const devices = api.devices.list.useQuery();
  const revoke = api.devices.revoke.useMutation({
    onMutate: async ({ id }) => {
      await utils.devices.list.cancel();
      const previous = utils.devices.list.getData();
      utils.devices.list.setData(undefined, (old) =>
        old?.filter((d) => d.id !== id),
      );
      return { previous };
    },
    onError: (_error, _input, context) => {
      utils.devices.list.setData(undefined, context?.previous);
      toast("Couldn't disconnect it");
    },
    onSettled: () => utils.devices.list.invalidate(),
  });
  const setHome = api.devices.setHome.useMutation({
    onMutate: async ({ id }) => {
      await utils.devices.list.cancel();
      const previous = utils.devices.list.getData();
      utils.devices.list.setData(undefined, (old) =>
        old?.map((d) => (d.kind === "mac" ? { ...d, home: d.id === id } : d)),
      );
      return { previous };
    },
    onError: (_error, _input, context) => {
      utils.devices.list.setData(undefined, context?.previous);
      toast("Couldn't change the home Mac");
    },
    onSettled: () => utils.devices.list.invalidate(),
  });
  if (!devices.data) return <div className="h-14" />;
  const shown = devices.data.filter((d) => d.kind === kind);
  if (shown.length === 0) {
    return (
      <p className="text-text-2 flex min-h-11 items-center px-3">
        {kind === "phone" ? "No iPhones signed in" : "No Macs signed in"}
      </p>
    );
  }
  return shown.map((device) => (
    <div key={device.id} className="flex min-h-14 items-center gap-3 px-3 py-2">
      <span className="text-text-2 flex size-8 shrink-0 items-center justify-center">
        <Icon icon={kind === "phone" ? Smartphone : Laptop} size={18} />
      </span>
      <span className="min-w-0 flex-1">
        <span className="block truncate font-semibold">{device.name}</span>
        <span className="text-text-2 block truncate text-[12px]">
          {device.home && "Home Mac · "}
          {device.lastUsedAt ? (
            <>
              Last used <When date={device.lastUsedAt} style="dayAndTime" />
            </>
          ) : (
            <>
              Signed in <When date={device.createdAt} style="dayAndTime" />
            </>
          )}
        </span>
      </span>
      {kind === "mac" && !device.home && (
        <button
          type="button"
          className="text-accent-text hover:bg-fill h-7 rounded-md px-2"
          onClick={() => setHome.mutate({ id: device.id })}
        >
          Make Home Mac
        </button>
      )}
      <button
        type="button"
        className="text-text-2 hover:text-danger hover:bg-fill h-7 rounded-md px-2"
        onClick={() => {
          if (
            confirm(
              `Disconnect ${device.name}? It stops syncing until you sign in on it again.`,
            )
          ) {
            revoke.mutate({ id: device.id });
          }
        }}
      >
        Disconnect
      </button>
    </div>
  ));
}
