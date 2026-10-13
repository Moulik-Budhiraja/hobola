"use client";

import { useRouter } from "next/navigation";
import { useState } from "react";

import { api } from "~/trpc/react";

import { initial } from "./format";

/** Who is in a space. Owners invite by email and manage roles. */
export function Members({
  spaceId,
  viewerId,
  isOwner,
}: {
  spaceId: string;
  viewerId: string;
  isOwner: boolean;
}) {
  const router = useRouter();
  const utils = api.useUtils();
  const members = api.spaces.members.useQuery({ id: spaceId });
  const people = api.spaces.people.useQuery(undefined, { enabled: isOwner });
  const [email, setEmail] = useState("");
  const refresh = () => utils.spaces.members.invalidate({ id: spaceId });
  const invite = api.spaces.invite.useMutation({
    onSuccess: async () => {
      setEmail("");
      await refresh();
    },
  });
  const cancel = api.spaces.cancelInvite.useMutation({ onSuccess: refresh });
  const setRole = api.spaces.setRole.useMutation({ onSuccess: refresh });
  const remove = api.spaces.removeMember.useMutation({
    onSuccess: async (_data, input) => {
      if (input.userId === viewerId) {
        router.push("/");
        router.refresh();
      } else await refresh();
    },
  });
  const joined = members.data?.joined ?? [];
  const suggestions = (people.data ?? []).filter(
    (p) => !joined.some((j) => j.id === p.id),
  );

  return (
    <div className="flex flex-col gap-6">
      {isOwner && (
        <form
          className="flex gap-2"
          onSubmit={(e) => {
            e.preventDefault();
            if (email.trim())
              invite.mutate({ id: spaceId, email: email.trim() });
          }}
        >
          <input
            list="people"
            type="email"
            value={email}
            onChange={(e) => setEmail(e.target.value)}
            placeholder="name@proletic.co"
            className="border-line bg-bg min-w-0 flex-1 rounded-md border px-2 py-1.5"
          />
          <datalist id="people">
            {suggestions.map((p) => (
              <option key={p.id} value={p.email}>
                {p.name}
              </option>
            ))}
          </datalist>
          <button
            className="bg-accent rounded-md px-3 py-1.5 font-medium text-white disabled:opacity-50"
            disabled={invite.isPending}
          >
            Invite
          </button>
        </form>
      )}
      {invite.error && <p className="text-danger">{invite.error.message}</p>}
      <ul>
        {joined.map((member) => (
          <li
            key={member.id}
            className="border-line flex items-center gap-3 border-b py-2.5 last:border-b-0"
          >
            <span className="bg-fill flex size-7 items-center justify-center rounded-full text-[12px] font-semibold">
              {initial(member.name ?? member.email)}
            </span>
            <span className="min-w-0 flex-1">
              <span className="block truncate font-medium">
                {member.name ?? member.email}
              </span>
              <span className="text-text-2 block truncate">{member.email}</span>
            </span>
            {isOwner && member.id !== viewerId ? (
              <select
                value={member.role}
                onChange={(e) =>
                  setRole.mutate({
                    id: spaceId,
                    userId: member.id,
                    role: e.target.value as "owner" | "member",
                  })
                }
                className="text-text-2 bg-transparent"
              >
                <option value="member">Member</option>
                <option value="owner">Owner</option>
              </select>
            ) : (
              <span className="text-text-2">
                {member.role === "owner" ? "Owner" : "Member"}
              </span>
            )}
            {(isOwner || member.id === viewerId) && (
              <button
                className="text-text-2 hover:text-danger"
                onClick={() =>
                  remove.mutate({ id: spaceId, userId: member.id })
                }
              >
                {member.id === viewerId ? "Leave" : "Remove"}
              </button>
            )}
          </li>
        ))}
        {(members.data?.invited ?? []).map((invited) => (
          <li
            key={invited}
            className="border-line flex items-center gap-3 border-b py-2.5 last:border-b-0"
          >
            <span className="border-line flex size-7 items-center justify-center rounded-full border text-[12px]">
              {initial(invited)}
            </span>
            <span className="min-w-0 flex-1 truncate">{invited}</span>
            <span className="text-text-2">Invited</span>
            {isOwner && (
              <button
                className="text-text-2 hover:text-danger"
                onClick={() => cancel.mutate({ id: spaceId, email: invited })}
              >
                Cancel
              </button>
            )}
          </li>
        ))}
      </ul>
      {remove.error && <p className="text-danger">{remove.error.message}</p>}
    </div>
  );
}
