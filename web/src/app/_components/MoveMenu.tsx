"use client";

import {
  ChevronDown,
  Folder,
  FolderLock,
  FolderPlus,
  Lock,
  Search,
  Users,
  type LucideIcon,
} from "lucide-react";
import { useMemo, useState } from "react";

import { api } from "~/trpc/react";

import {
  placeOf,
  useCreateFolder,
  useMoveFolder,
  useMoveNote,
  type Place,
  type Space,
} from "./cache";
import { folderDestinations, folderOptions } from "./folders";
import { Icon, InlineName, MenuItem, MenuSeparator, Popover } from "./ui";

type Option = {
  key: string;
  label: string;
  icon: LucideIcon;
  depth: number;
  place: Place;
  count?: number;
};

export function placeIcon(
  kind: "mine" | "space" | "folder",
  restricted = false,
) {
  if (kind === "mine") return Lock;
  if (kind === "space") return Users;
  return restricted ? FolderLock : Folder;
}

/**
 * Where a note is filed, as a pill that opens a searchable list of My notes,
 * spaces and folders to move it to. Only its owner sees the pill.
 */
export function MoveMenu({
  noteId,
  place,
  onOpenChange,
}: {
  noteId: string;
  place: Place;
  onOpenChange?: (open: boolean) => void;
}) {
  const { data: spaces = [] } = api.spaces.list.useQuery();
  const current = placeOf(spaces, place);
  const icon = placeIcon(
    current.kind,
    current.kind === "folder" && current.folder.restricted,
  );
  return (
    <Popover
      width={300}
      onOpenChange={onOpenChange}
      trigger={({ open, toggle }) => (
        <button
          type="button"
          onClick={toggle}
          className={`border-line text-text-2 hover:text-text flex h-7 max-w-[132px] items-center gap-1.5 rounded-full border px-2.5 sm:max-w-[200px] ${open ? "bg-fill text-text" : "bg-bg hover:bg-fill"}`}
        >
          <Icon icon={icon} size={13} className="shrink-0" />
          <span className="truncate">
            {current.kind === "mine" ? "Private" : current.name}
          </span>
          <Icon icon={ChevronDown} size={12} className="shrink-0" />
        </button>
      )}
    >
      {(close) => <MoveList noteId={noteId} place={place} close={close} />}
    </Popover>
  );
}

function MoveList({
  noteId,
  place,
  close,
}: {
  noteId: string;
  place: Place;
  close: () => void;
}) {
  const { data: spaces = [] } = api.spaces.list.useQuery();
  const move = useMoveNote();
  const createFolder = useCreateFolder();
  const [creating, setCreating] = useState<string | null>(null);
  const [newIn, setNewIn] = useState(place.spaceId ?? spaces[0]?.id ?? "");

  const options = useMemo(() => {
    const all: Option[] = [
      {
        key: "mine",
        label: "My notes",
        icon: Lock,
        depth: 0,
        place: { spaceId: null, folderId: null },
      },
    ];
    for (const space of spaces) {
      all.push(spaceOption(space));
      for (const each of folderOptions(space.folders)) {
        all.push(folderOption(space, each));
      }
    }
    return all;
  }, [spaces]);

  if (creating !== null) {
    return (
      <div className="flex flex-col gap-2 p-2">
        <div className="text-text-2 text-[11px] font-semibold">New folder</div>
        {spaces.length > 1 && (
          <div className="-mx-1 flex flex-col">
            {spaces.map((s) => (
              <MenuItem
                key={s.id}
                icon={Users}
                checked={s.id === newIn}
                onClick={() => setNewIn(s.id)}
              >
                {s.name}
              </MenuItem>
            ))}
          </div>
        )}
        <InlineName
          placeholder="Folder name"
          initialValue={creating}
          onCancel={() => setCreating(null)}
          onSubmit={(name) => {
            const id = crypto.randomUUID();
            close();
            createFolder.mutate(
              { id, spaceId: newIn, parentId: null, name },
              {
                onSuccess: () =>
                  move.mutate({ id: noteId, spaceId: newIn, folderId: id }),
              },
            );
          }}
        />
      </div>
    );
  }

  return (
    <PlaceList
      options={options}
      current={place}
      close={close}
      onChoose={(to) => move.mutate({ id: noteId, ...to })}
      onNewFolder={spaces.length > 0 ? setCreating : undefined}
    />
  );
}

function spaceOption(space: Space): Option {
  return {
    key: space.id,
    label: space.name,
    icon: Users,
    depth: 0,
    place: { spaceId: space.id, folderId: null },
    count: space.noteCount,
  };
}

function folderOption(
  space: Space,
  { folder, depth }: ReturnType<typeof folderOptions>[number],
): Option {
  return {
    key: folder.id,
    label: folder.name,
    icon: folder.restricted ? FolderLock : Folder,
    depth: depth + 1,
    place: { spaceId: space.id, folderId: folder.id },
    count: folder.noteCount,
  };
}

/**
 * The places a folder can go, in the same list a note is moved with: the top
 * of its space and the folders in it, without itself and what's inside it.
 */
export function MoveFolderList({
  space,
  folderId,
  close,
}: {
  space: Space;
  folderId: string;
  close: () => void;
}) {
  const move = useMoveFolder();
  const folder = space.folders.find((f) => f.id === folderId);
  const options = useMemo(
    () => [
      spaceOption(space),
      ...folderDestinations(space.folders, folderId).map((each) =>
        folderOption(space, each),
      ),
    ],
    [space, folderId],
  );
  return (
    <PlaceList
      options={options}
      current={{ spaceId: space.id, folderId: folder?.parentId ?? null }}
      close={close}
      onChoose={(to) => move.mutate({ id: folderId, parentId: to.folderId })}
    />
  );
}

/** A searchable list of places. The one something is in now is ticked. */
function PlaceList({
  options: all,
  current,
  close,
  onChoose,
  onNewFolder,
}: {
  options: Option[];
  current: Place;
  close: () => void;
  /** Called with the place chosen, unless it's the current one. */
  onChoose: (place: Place) => void;
  /** Shows New folder, which is handed what was typed. */
  onNewFolder?: (typed: string) => void;
}) {
  const [query, setQuery] = useState("");
  const [active, setActive] = useState(0);
  const options = useMemo(() => {
    const words = query.toLowerCase().split(/\s+/).filter(Boolean);
    if (words.length === 0) return all;
    return all
      .filter((o) => words.every((w) => o.label.toLowerCase().includes(w)))
      .map((o) => ({ ...o, depth: 0 }));
  }, [all, query]);

  const isCurrent = (o: Place) =>
    o.spaceId === current.spaceId && o.folderId === current.folderId;

  const choose = (option: Option | undefined) => {
    if (!option) return;
    close();
    if (!isCurrent(option.place)) onChoose(option.place);
  };

  return (
    <div className="flex flex-col">
      <div className="flex h-9 items-center gap-2 px-2">
        <input
          autoFocus
          value={query}
          placeholder="Search"
          onChange={(e) => {
            setQuery(e.target.value);
            setActive(0);
          }}
          onKeyDown={(e) => {
            if (e.key === "ArrowDown") {
              e.preventDefault();
              setActive((a) => Math.min(a + 1, options.length - 1));
            } else if (e.key === "ArrowUp") {
              e.preventDefault();
              setActive((a) => Math.max(a - 1, 0));
            } else if (e.key === "Enter") {
              choose(options[active]);
            }
          }}
          className="min-w-0 flex-1 bg-transparent outline-none"
        />
        <Icon icon={Search} size={14} className="text-text-3" />
      </div>
      <MenuSeparator />
      <div className="max-h-[320px] overflow-y-auto">
        {options.map((option, index) => (
          <MenuItem
            key={option.key}
            icon={option.icon}
            depth={option.depth}
            active={index === active && query !== ""}
            checked={isCurrent(option.place)}
            trailing={
              isCurrent(option.place) || !option.count
                ? undefined
                : option.count
            }
            onClick={() => choose(option)}
          >
            {option.label}
          </MenuItem>
        ))}
        {options.length === 0 && (
          <div className="text-text-2 px-2 py-1.5">No matches</div>
        )}
      </div>
      {onNewFolder && (
        <>
          <MenuSeparator />
          <MenuItem icon={FolderPlus} onClick={() => onNewFolder(query)}>
            New folder
          </MenuItem>
        </>
      )}
    </div>
  );
}
