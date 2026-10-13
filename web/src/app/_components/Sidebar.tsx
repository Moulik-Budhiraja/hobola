"use client";

import Link from "next/link";
import { usePathname, useRouter } from "next/navigation";
import { useState } from "react";

import type { FolderNode, SpaceSummary } from "~/server/library";
import { api } from "~/trpc/react";

import { childrenOf } from "./folders";
import { initial } from "./format";

/** Home, then each space with its folders, then the account. */
export function Sidebar({
  spaces,
  user,
}: {
  spaces: SpaceSummary[];
  user: { name: string; email: string };
}) {
  const pathname = usePathname();
  const router = useRouter();
  const [adding, setAdding] = useState(false);
  const create = api.spaces.create.useMutation({
    onSuccess: ({ id }) => {
      setAdding(false);
      router.push(`/spaces/${id}`);
      router.refresh();
    },
  });

  return (
    <nav className="border-line bg-sidebar flex h-full flex-col border-r px-2.5 pt-4 pb-3">
      <Row href="/" label="Home" selected={pathname === "/"} />
      <Row href="/my" label="My notes" selected={pathname === "/my"} />

      <div className="text-text-3 mt-6 mb-1 flex items-center justify-between px-2 text-[11px] font-semibold">
        <span>Spaces</span>
        <button
          className="hover:text-text-2 text-[15px] leading-none"
          title="New space"
          onClick={() => setAdding(true)}
        >
          +
        </button>
      </div>
      <div className="flex min-h-0 flex-1 flex-col gap-0.5 overflow-y-auto">
        {spaces.map((space) => (
          <div key={space.id}>
            <Row
              href={`/spaces/${space.id}`}
              label={space.name}
              selected={
                pathname === `/spaces/${space.id}` ||
                pathname.startsWith(`/spaces/${space.id}/members`)
              }
            />
            <FolderTree
              spaceId={space.id}
              folders={space.folders}
              parentId={null}
              depth={1}
              pathname={pathname}
            />
          </div>
        ))}
        {adding && (
          <InlineName
            placeholder="Space name"
            onCancel={() => setAdding(false)}
            onSubmit={(name) => create.mutate({ name })}
          />
        )}
        {spaces.length === 0 && !adding && (
          <button
            className="text-text-2 hover:text-text px-2 py-1 text-left"
            onClick={() => setAdding(true)}
          >
            New space
          </button>
        )}
      </div>

      <div className="border-line mt-3 flex flex-col gap-0.5 border-t pt-2">
        <Row
          href="/download"
          label="Download for Mac"
          selected={pathname === "/download"}
        />
        <Link
          href="/settings"
          className={`flex items-center gap-2 rounded-md px-2 py-1.5 ${pathname === "/settings" ? "bg-selection" : "hover:bg-fill"}`}
        >
          <span className="bg-fill flex size-[22px] items-center justify-center rounded-full text-[11px] font-semibold">
            {initial(user.name)}
          </span>
          <span className="truncate">{user.name}</span>
        </Link>
      </div>
    </nav>
  );
}

function FolderTree({
  spaceId,
  folders,
  parentId,
  depth,
  pathname,
}: {
  spaceId: string;
  folders: FolderNode[];
  parentId: string | null;
  depth: number;
  pathname: string;
}) {
  return childrenOf(folders, parentId).map((folder) => {
    const href = `/spaces/${spaceId}/folders/${folder.id}`;
    return (
      <div key={folder.id}>
        <Row
          href={href}
          label={folder.name}
          selected={pathname === href}
          depth={depth}
        />
        <FolderTree
          spaceId={spaceId}
          folders={folders}
          parentId={folder.id}
          depth={depth + 1}
          pathname={pathname}
        />
      </div>
    );
  });
}

function Row({
  href,
  label,
  selected,
  depth = 0,
}: {
  href: string;
  label: string;
  selected: boolean;
  depth?: number;
}) {
  return (
    <Link
      href={href}
      className={`block truncate rounded-md py-1 pr-2 ${selected ? "bg-selection font-medium" : "hover:bg-fill"}`}
      style={{ paddingLeft: 8 + depth * 14 }}
    >
      {label}
    </Link>
  );
}

export function InlineName({
  placeholder,
  initialValue = "",
  onSubmit,
  onCancel,
}: {
  placeholder: string;
  initialValue?: string;
  onSubmit: (name: string) => void;
  onCancel: () => void;
}) {
  const [value, setValue] = useState(initialValue);
  return (
    <form
      onSubmit={(e) => {
        e.preventDefault();
        if (value.trim()) onSubmit(value.trim());
      }}
    >
      <input
        autoFocus
        value={value}
        placeholder={placeholder}
        onChange={(e) => setValue(e.target.value)}
        onBlur={() => (value.trim() ? onSubmit(value.trim()) : onCancel())}
        onKeyDown={(e) => e.key === "Escape" && onCancel()}
        className="border-accent bg-bg w-full rounded-md border px-2 py-1 outline-none"
      />
    </form>
  );
}
