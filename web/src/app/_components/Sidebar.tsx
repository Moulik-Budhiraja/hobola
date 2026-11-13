"use client";

import {
  ChevronsUpDown,
  Download,
  Folder,
  FolderLock,
  House,
  Lock,
  Plus,
  Users,
  type LucideIcon,
} from "lucide-react";
import Link from "next/link";
import { usePathname, useRouter } from "next/navigation";
import { useState } from "react";

import { api } from "~/trpc/react";

import { useCreateSpace, type NoteScope, type Space } from "./cache";
import { childrenOf } from "./folders";
import { initial } from "./format";
import { SearchField, useSearch } from "./Search";
import { Icon, InlineName } from "./ui";
import { useViewer } from "./Viewer";

/** Like the Mac's: search, Home, then My notes and each space with its folders, then the account. */
export function Sidebar() {
  const search = useSearch();
  // Nothing is selected while results are in place of the page.
  const pathname = usePathname();
  const here = search.searching ? "" : pathname;
  const router = useRouter();
  const viewer = useViewer();
  const [spaces] = api.spaces.list.useSuspenseQuery();
  const mine = api.notes.count.useQuery();
  const [adding, setAdding] = useState(false);
  const create = useCreateSpace();

  return (
    <nav className="bg-sidebar border-line flex h-full flex-col border-r px-2.5 pt-3 pb-3">
      {/* On a phone the field is in the bar above the page. */}
      <SearchField className="h-7 max-md:hidden" />
      <div className="flex flex-col gap-0.5 md:mt-4">
        <Row
          href="/"
          icon={House}
          label="Home"
          selected={here === "/"}
          scope={{ kind: "recent" }}
        />
      </div>

      <div className="text-text-3 mt-6 mb-1 flex h-4 items-center justify-between px-2 text-[11px] font-semibold">
        Spaces
        <button
          type="button"
          className="hover:text-text-2 -mr-1 rounded p-0.5"
          title="New Space"
          onClick={() => setAdding(true)}
        >
          <Icon icon={Plus} size={13} />
        </button>
      </div>
      <div className="-mx-2.5 flex min-h-0 flex-1 flex-col gap-0.5 overflow-y-auto px-2.5">
        <Row
          href="/my"
          icon={Lock}
          label="My notes"
          trailing={mine.data}
          selected={here === "/my"}
          scope={{ kind: "mine" }}
        />
        {spaces.map((space) => (
          <div key={space.id} className="flex flex-col gap-0.5">
            <Row
              href={`/spaces/${space.id}`}
              icon={Users}
              label={space.name}
              selected={
                here === `/spaces/${space.id}` ||
                here === `/spaces/${space.id}/members`
              }
              scope={{ kind: "folder", spaceId: space.id, folderId: null }}
            />
            <FolderTree
              space={space}
              parentId={null}
              depth={1}
              pathname={here}
            />
          </div>
        ))}
        {adding && (
          <div className="flex h-7 items-center gap-2 px-2">
            <span className="text-text-2 flex w-[18px] justify-center">
              <Icon icon={Users} />
            </span>
            <InlineName
              placeholder="Space name"
              className="-ml-1 h-6"
              onCancel={() => setAdding(false)}
              onSubmit={(name) => {
                const id = crypto.randomUUID();
                setAdding(false);
                create.mutate(
                  { id, name },
                  { onSuccess: () => router.push(`/spaces/${id}`) },
                );
              }}
            />
          </div>
        )}
      </div>

      <div className="mt-3 flex flex-col gap-0.5">
        <Row
          href="/download"
          icon={Download}
          label="Download for Mac"
          selected={here === "/download"}
        />
      </div>
      <div className="bg-line my-2 h-px" />
      <Link
        href="/settings"
        onClick={() => search.setQuery("")}
        className={`flex h-8 items-center gap-2 rounded-md px-2 ${here === "/settings" ? "bg-selection" : "hover:bg-fill"}`}
      >
        <span className="bg-bg flex size-[22px] items-center justify-center rounded-md text-[11px] font-semibold">
          {initial(viewer.name)}
        </span>
        <span className="min-w-0 flex-1 truncate font-semibold">
          {viewer.name}
        </span>
        <Icon icon={ChevronsUpDown} size={12} className="text-text-3" />
      </Link>
    </nav>
  );
}

function FolderTree({
  space,
  parentId,
  depth,
  pathname,
}: {
  space: Space;
  parentId: string | null;
  depth: number;
  pathname: string;
}) {
  return childrenOf(space.folders, parentId).map((folder) => {
    const href = `/spaces/${space.id}/folders/${folder.id}`;
    return (
      <div key={folder.id} className="flex flex-col gap-0.5">
        <Row
          href={href}
          icon={folder.restricted ? FolderLock : Folder}
          label={folder.name}
          selected={pathname === href}
          depth={depth}
          scope={{ kind: "folder", spaceId: space.id, folderId: folder.id }}
        />
        <FolderTree
          space={space}
          parentId={folder.id}
          depth={depth + 1}
          pathname={pathname}
        />
      </div>
    );
  });
}

/** A 28 pt row. Pointing at it starts loading its notes. */
function Row({
  href,
  icon,
  label,
  trailing,
  selected,
  depth = 0,
  scope,
}: {
  href: string;
  icon: LucideIcon;
  label: string;
  trailing?: React.ReactNode;
  selected: boolean;
  depth?: number;
  scope?: NoteScope;
}) {
  const utils = api.useUtils();
  const search = useSearch();
  return (
    <Link
      href={href}
      // Going somewhere from the sidebar ends a search.
      onClick={() => search.setQuery("")}
      onMouseEnter={() => scope && void utils.notes.list.prefetch(scope)}
      className={`flex h-7 shrink-0 items-center gap-2 rounded-md pr-2 ${selected ? "bg-selection" : "hover:bg-fill"}`}
      style={{ paddingLeft: 8 + depth * 12 }}
    >
      <span
        className={`flex w-[18px] shrink-0 justify-center ${selected ? "" : "text-text-2"}`}
      >
        <Icon icon={icon} />
      </span>
      <span className="min-w-0 flex-1 truncate">{label}</span>
      {trailing !== undefined && (
        <span className="text-text-3 text-[11px] tabular-nums">{trailing}</span>
      )}
    </Link>
  );
}
