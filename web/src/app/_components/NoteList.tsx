"use client";

import { ExternalLink, MoreHorizontal, AlignLeft } from "lucide-react";
import Link from "next/link";
import { useEffect, useState } from "react";

import { api } from "~/trpc/react";

import { placeOf, type NoteItem, type NoteScope } from "./cache";
import { day, time } from "./format";
import { CopyLinkItems } from "./LinkItems";
import { MoveMenu, placeIcon } from "./MoveMenu";
import { NoteRowsSkeleton } from "./Skeleton";
import { Icon, MenuItem, MenuSeparator, NoteAvatar, Popover } from "./ui";
import { useViewer } from "./Viewer";

/** True once the page is running in the browser, for anything in the reader's timezone. */
export function useMounted() {
  const [mounted, setMounted] = useState(false);
  useEffect(() => setMounted(true), []);
  return mounted;
}

/** Notes grouped by the day they started, newest first, like the Mac's lists. */
export function NoteList({
  scope,
  here,
}: {
  scope: NoteScope;
  /** The space or folder the list is in. Notes filed elsewhere, such as in
   * a folder inside it, say where. */
  here?: { spaceId: string; folderId: string | null };
}) {
  const [notes] = api.notes.list.useSuspenseQuery(scope);
  const mounted = useMounted();
  if (notes.length === 0)
    return <p className="text-text-2 px-2">No notes yet</p>;
  // Days are the reader's own, so the rows wait for the browser.
  if (!mounted) return <NoteRowsSkeleton rows={Math.min(notes.length, 6)} />;
  const groups = new Map<string, NoteItem[]>();
  for (const note of notes) {
    const key = day(new Date(note.startedAt));
    groups.set(key, [...(groups.get(key) ?? []), note]);
  }
  return (
    <div className="flex flex-col gap-6">
      {[...groups.entries()].map(([label, items]) => (
        <section key={label} className="flex flex-col gap-1">
          <h2 className="text-text-2 px-2 pb-1 font-semibold">{label}</h2>
          <ul className="flex flex-col gap-1">
            {items.map((note) => (
              <NoteRow key={note.id} note={note} here={here} />
            ))}
          </ul>
        </section>
      ))}
    </div>
  );
}

/**
 * A 52 pt row. Pointing at it loads the note, and for its owner shows where
 * it's filed as a pill to move it, and a menu to copy links.
 */
function NoteRow({
  note,
  here,
}: {
  note: NoteItem;
  here?: { spaceId: string; folderId: string | null };
}) {
  const viewer = useViewer();
  const utils = api.useUtils();
  const { data: spaces = [] } = api.spaces.list.useQuery();
  const [menuOpen, setMenuOpen] = useState(false);
  const [moveOpen, setMoveOpen] = useState(false);
  const mine = note.ownerId === viewer.id;
  const place = placeOf(spaces, note);
  const pinned = menuOpen || moveOpen;
  const subtitle =
    note.people.length > 0
      ? note.people.join(", ")
      : mine
        ? "Me"
        : (note.ownerName ?? "");

  return (
    <li className="group relative">
      <Link
        href={`/notes/${note.id}`}
        aria-label={note.title}
        onMouseEnter={() => void utils.notes.get.prefetch({ id: note.id })}
        className="absolute inset-0 rounded-lg"
      />
      <div
        className={`pointer-events-none relative flex h-[52px] items-center gap-3 rounded-lg px-2 ${pinned ? "bg-fill" : "group-hover:bg-fill"}`}
      >
        <NoteAvatar faces={note.faces} fallback={AlignLeft} />
        <span className="min-w-0 flex-1">
          <span className="block truncate font-semibold">{note.title}</span>
          <span className="text-text-2 block truncate text-[12px]">
            {subtitle}
          </span>
        </span>
        <span
          className={`text-text-2 flex shrink-0 items-center gap-4 ${mine ? (pinned ? "hidden" : "group-hover:hidden") : ""}`}
        >
          {place.kind !== "mine" &&
            (here?.spaceId !== note.spaceId ||
              here.folderId !== note.folderId) && (
              <span className="flex max-w-[180px] items-center gap-1.5 max-sm:hidden">
                <Icon
                  icon={placeIcon(
                    place.kind,
                    place.kind === "folder" && place.folder.restricted,
                  )}
                  size={13}
                  className="shrink-0"
                />
                <span className="truncate">{place.name}</span>
              </span>
            )}
          <span className="tabular-nums">{time(new Date(note.startedAt))}</span>
        </span>
        {mine && !note.unsorted && (
          <span
            className={`pointer-events-auto shrink-0 items-center gap-1 ${pinned ? "flex" : "hidden group-hover:flex"}`}
          >
            <MoveMenu
              noteId={note.id}
              place={note}
              onOpenChange={setMoveOpen}
            />
            <RowMenu
              noteId={note.id}
              inSpace={note.spaceId !== null}
              onOpenChange={setMenuOpen}
            />
          </span>
        )}
      </div>
    </li>
  );
}

function RowMenu({
  noteId,
  inSpace,
  onOpenChange,
}: {
  noteId: string;
  inSpace: boolean;
  onOpenChange: (open: boolean) => void;
}) {
  return (
    <Popover
      width={240}
      onOpenChange={onOpenChange}
      trigger={({ open, toggle }) => (
        <button
          type="button"
          title="More"
          onClick={toggle}
          className={`text-text-2 hover:text-text flex size-7 items-center justify-center rounded-full ${open ? "bg-fill" : "hover:bg-fill"}`}
        >
          <Icon icon={MoreHorizontal} size={16} />
        </button>
      )}
    >
      {(close) => (
        <>
          <CopyLinkItems noteId={noteId} inSpace={inSpace} close={close} />
          <MenuSeparator />
          <MenuItem
            icon={ExternalLink}
            onClick={() => {
              close();
              window.open(`/notes/${noteId}`, "_blank");
            }}
          >
            Open in New Tab
          </MenuItem>
        </>
      )}
    </Popover>
  );
}
