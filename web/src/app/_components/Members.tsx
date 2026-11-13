"use client";

import { ChevronDown, LogOut, UserMinus, Users } from "lucide-react";
import Link from "next/link";
import { useRouter } from "next/navigation";
import { useState } from "react";

import { api } from "~/trpc/react";

import { type Space } from "./cache";
import { initial } from "./format";
import { Page } from "./Page";
import { Missing } from "./Problem";
import { useToast } from "./Toast";
import {
  Icon,
  MenuItem,
  MenuSeparator,
  nameHue,
  PageHeader,
  plural,
  Popover,
} from "./ui";
import { useViewer } from "./Viewer";

/** Who is in a space. Owners invite by email and manage roles. */
export function MembersView({ spaceId }: { spaceId: string }) {
  const [spaces] = api.spaces.list.useSuspenseQuery();
  const space = spaces.find((s) => s.id === spaceId);
  if (!space) {
    return (
      <Page>
        <Missing />
      </Page>
    );
  }
  return <MembersPage space={space} />;
}

/** A space this person is in, so its members can be asked for. */
function MembersPage({ space }: { space: Space }) {
  const spaceId = space.id;
  const [members] = api.spaces.members.useSuspenseQuery({ id: spaceId });
  const count = members.joined.length;
  return (
    <Page>
      <PageHeader
        icon={Users}
        path={
          <Link href={`/spaces/${spaceId}`} className="hover:underline">
            {space.name}
          </Link>
        }
        title="Members"
        meta={[{ icon: Users, text: plural(count, "person", "people") }]}
      />
      <div className="mt-12">
        <Members spaceId={spaceId} isOwner={space.role === "owner"} />
      </div>
    </Page>
  );
}

type MembersData = {
  joined: {
    id: string;
    name: string | null;
    email: string;
    image: string | null;
    role: "owner" | "member";
  }[];
  invited: string[];
};

function Members({ spaceId, isOwner }: { spaceId: string; isOwner: boolean }) {
  const router = useRouter();
  const viewer = useViewer();
  const utils = api.useUtils();
  const toast = useToast();
  const [members] = api.spaces.members.useSuspenseQuery({ id: spaceId });
  const people = api.spaces.people.useQuery(undefined, { enabled: isOwner });
  const [email, setEmail] = useState("");

  /** Shows a change to the list straight away. If it fails, puts it back and says so. */
  const optimistic = <Input,>(
    failure: (input: Input) => string,
    change: (data: MembersData, input: Input) => MembersData,
  ) => ({
    onMutate: async (input: Input) => {
      await utils.spaces.members.cancel({ id: spaceId });
      const previous = utils.spaces.members.getData({ id: spaceId });
      if (previous) {
        utils.spaces.members.setData({ id: spaceId }, change(previous, input));
      }
      return { previous };
    },
    onError: (
      _error: unknown,
      input: Input,
      context?: { previous?: MembersData },
    ) => {
      if (context?.previous) {
        utils.spaces.members.setData({ id: spaceId }, context.previous);
      }
      toast(failure(input));
    },
    onSettled: () => utils.spaces.members.invalidate({ id: spaceId }),
  });

  const invite = api.spaces.invite.useMutation({
    onSuccess: () => setEmail(""),
    onError: () => toast("Couldn't invite them"),
    onSettled: () => utils.spaces.members.invalidate({ id: spaceId }),
  });
  const cancel = api.spaces.cancelInvite.useMutation(
    optimistic(
      () => "Couldn't cancel the invite",
      (data, input: { email: string }) => ({
        ...data,
        invited: data.invited.filter((e) => e !== input.email),
      }),
    ),
  );
  const setRole = api.spaces.setRole.useMutation(
    optimistic(
      () => "Couldn't change their role",
      (data, input: { userId: string; role: "owner" | "member" }) => ({
        ...data,
        joined: data.joined.map((m) =>
          m.id === input.userId ? { ...m, role: input.role } : m,
        ),
      }),
    ),
  );
  const remove = api.spaces.removeMember.useMutation({
    ...optimistic(
      (input) =>
        input.userId === viewer.id
          ? "Couldn't leave the space"
          : "Couldn't remove them",
      (data, input: { userId: string }) => ({
        ...data,
        joined: data.joined.filter((m) => m.id !== input.userId),
      }),
    ),
    onSuccess: (_data, input) => {
      if (input.userId === viewer.id) {
        void utils.spaces.list.invalidate();
        router.push("/");
      }
    },
  });

  const joined = members.joined;
  const suggestions = (people.data ?? []).filter(
    (p) => !joined.some((j) => j.id === p.id),
  );

  return (
    <div className="flex flex-col gap-6">
      {isOwner && (
        <form
          className="flex gap-2 px-2"
          onSubmit={(e) => {
            e.preventDefault();
            if (email.trim())
              invite.mutate({ id: spaceId, email: email.trim() });
          }}
        >
          <InviteField
            value={email}
            onChange={setEmail}
            suggestions={suggestions}
            onPick={(picked) => invite.mutate({ id: spaceId, email: picked })}
          />
          <button
            className="bg-accent h-8 rounded-md px-3 font-medium text-white disabled:opacity-50"
            disabled={invite.isPending || !email.trim()}
          >
            Invite
          </button>
        </form>
      )}
      <ul className="flex flex-col gap-1">
        {joined.map((member) => {
          const name = member.name ?? member.email;
          const isViewer = member.id === viewer.id;
          const role = member.role === "owner" ? "Owner" : "Member";
          return (
            <li
              key={member.id}
              className="flex h-[52px] items-center gap-3 rounded-lg px-2"
            >
              <span
                className="flex size-8 shrink-0 items-center justify-center rounded-full text-[13px] font-semibold text-white"
                style={{ background: nameHue(name) }}
              >
                {initial(name)}
              </span>
              <span className="min-w-0 flex-1">
                <span className="block truncate font-semibold">
                  {name}
                  {isViewer && <span className="text-text-2"> (you)</span>}
                </span>
                <span className="text-text-2 block truncate text-[12px]">
                  {member.email}
                </span>
              </span>
              {isOwner || isViewer ? (
                <Popover
                  width={200}
                  trigger={({ open, toggle }) => (
                    <button
                      type="button"
                      onClick={toggle}
                      className={`text-text-2 hover:text-text flex h-7 items-center gap-1 rounded-md px-2 ${open ? "bg-fill" : "hover:bg-fill"}`}
                    >
                      {role}
                      <Icon icon={ChevronDown} size={12} />
                    </button>
                  )}
                >
                  {(close) => (
                    <>
                      {isOwner && !isViewer && (
                        <>
                          {(["owner", "member"] as const).map((value) => (
                            <MenuItem
                              key={value}
                              checked={member.role === value}
                              onClick={() => {
                                close();
                                setRole.mutate({
                                  id: spaceId,
                                  userId: member.id,
                                  role: value,
                                });
                              }}
                            >
                              {value === "owner" ? "Owner" : "Member"}
                            </MenuItem>
                          ))}
                          <MenuSeparator />
                        </>
                      )}
                      <MenuItem
                        icon={isViewer ? LogOut : UserMinus}
                        danger
                        onClick={() => {
                          close();
                          if (
                            !isViewer ||
                            confirm(
                              "Leave this space? You'll need an invite to come back.",
                            )
                          ) {
                            remove.mutate({ id: spaceId, userId: member.id });
                          }
                        }}
                      >
                        {isViewer ? "Leave Space" : "Remove from Space"}
                      </MenuItem>
                    </>
                  )}
                </Popover>
              ) : (
                <span className="text-text-2 px-2">{role}</span>
              )}
            </li>
          );
        })}
        {members.invited.map((invited) => (
          <li
            key={invited}
            className="flex h-[52px] items-center gap-3 rounded-lg px-2"
          >
            <span className="border-line text-text-2 flex size-8 shrink-0 items-center justify-center rounded-full border text-[13px]">
              {initial(invited)}
            </span>
            <span className="min-w-0 flex-1">
              <span className="block truncate font-semibold">{invited}</span>
              <span className="text-text-2 block text-[12px]">
                Invited, hasn&apos;t signed in yet
              </span>
            </span>
            {isOwner && (
              <button
                type="button"
                className="text-text-2 hover:text-danger hover:bg-fill h-7 rounded-md px-2"
                onClick={() => cancel.mutate({ id: spaceId, email: invited })}
              >
                Cancel Invite
              </button>
            )}
          </li>
        ))}
      </ul>
    </div>
  );
}

/**
 * An email field that suggests people who have signed in but aren't in the
 * space yet, in a menu under it.
 */
function InviteField({
  value,
  onChange,
  suggestions,
  onPick,
}: {
  value: string;
  onChange: (value: string) => void;
  suggestions: { id: string; name: string | null; email: string }[];
  onPick: (email: string) => void;
}) {
  const [focused, setFocused] = useState(false);
  const [active, setActive] = useState(0);
  const words = value.toLowerCase().trim();
  const matches = suggestions
    .filter(
      (p) =>
        words === "" ||
        p.email.toLowerCase().includes(words) ||
        (p.name ?? "").toLowerCase().includes(words),
    )
    .slice(0, 6);
  const open = focused && matches.length > 0;
  return (
    <div className="relative min-w-0 flex-1">
      <input
        type="email"
        value={value}
        onChange={(e) => {
          onChange(e.target.value);
          setActive(0);
        }}
        onFocus={() => setFocused(true)}
        onBlur={() => setFocused(false)}
        onKeyDown={(e) => {
          if (!open) return;
          if (e.key === "ArrowDown") {
            e.preventDefault();
            setActive((a) => Math.min(a + 1, matches.length - 1));
          } else if (e.key === "ArrowUp") {
            e.preventDefault();
            setActive((a) => Math.max(a - 1, 0));
          } else if (e.key === "Enter" && matches[active]) {
            e.preventDefault();
            onPick(matches[active].email);
          } else if (e.key === "Escape") {
            setFocused(false);
          }
        }}
        placeholder="name@proletic.co"
        className="bg-fill focus:ring-accent h-8 w-full rounded-md px-2.5 outline-none focus:ring-2"
      />
      {open && (
        <div className="border-line bg-menu absolute top-[calc(100%+4px)] right-0 left-0 z-30 rounded-[10px] border p-1 shadow-[0_8px_30px_rgb(0_0_0/0.18)]">
          {matches.map((person, index) => (
            <button
              key={person.id}
              type="button"
              // Picks before the field loses focus and closes the menu.
              onMouseDown={(e) => {
                e.preventDefault();
                onPick(person.email);
              }}
              onMouseEnter={() => setActive(index)}
              className={`flex h-9 w-full items-center gap-2.5 rounded-md px-2 text-left ${index === active ? "bg-fill" : ""}`}
            >
              <span
                className="flex size-6 shrink-0 items-center justify-center rounded-full text-[11px] font-semibold text-white"
                style={{ background: nameHue(person.name ?? person.email) }}
              >
                {initial(person.name ?? person.email)}
              </span>
              <span className="min-w-0 flex-1 truncate">
                {person.name ?? person.email}
                <span className="text-text-2"> {person.email}</span>
              </span>
            </button>
          ))}
        </div>
      )}
    </div>
  );
}
