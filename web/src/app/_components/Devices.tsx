"use client";

import { api } from "~/trpc/react";

import { When } from "./When";

export function Devices() {
  const utils = api.useUtils();
  const devices = api.devices.list.useQuery();
  const revoke = api.devices.revoke.useMutation({
    onSuccess: () => utils.devices.list.invalidate(),
  });
  if (devices.data?.length === 0)
    return <p className="text-text-2">No Macs signed in</p>;
  return (
    <ul>
      {(devices.data ?? []).map((device) => (
        <li
          key={device.id}
          className="border-line flex items-center gap-3 border-b py-2.5 last:border-b-0"
        >
          <span className="min-w-0 flex-1">
            <span className="block truncate font-medium">{device.name}</span>
            <span className="text-text-2 block">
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
          <button
            className="text-text-2 hover:text-danger"
            onClick={() => revoke.mutate({ id: device.id })}
          >
            Sign out
          </button>
        </li>
      ))}
    </ul>
  );
}
