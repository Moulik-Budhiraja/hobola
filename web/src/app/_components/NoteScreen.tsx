"use client";

import { FileText, Link as LinkIcon, Share } from "lucide-react";
import Link from "next/link";
import { useSearchParams } from "next/navigation";
import { useEffect } from "react";

import { api, type RouterOutputs } from "~/trpc/react";

import { useTitle } from "./Boundary";
import { CopyLinkItems } from "./LinkItems";
import { hrefOf, pathTo, placeOf } from "./cache";
import { accessLabels, useCopyText, useLinkTranscript } from "./links";
import { noteMarkdown } from "./markdown";
import { MoveMenu, placeIcon } from "./MoveMenu";
import { NoteView } from "./NoteView";
import { useToast } from "./Toast";
import { focusedLine } from "./Transcript";
import {
  Icon,
  MenuItem,
  MenuLabel,
  MenuSeparator,
  Popover,
  ToolbarButton,
} from "./ui";
import { useViewer } from "./Viewer";

/** A note in the app, from the cache. Its owner can move it and share links. */
export function NoteScreen({ id }: { id: string }) {
  const viewer = useViewer();
  const [note] = api.notes.get.useSuspenseQuery({ id });
  const { data: spaces = [] } = api.spaces.list.useQuery();
  useTitle(note.title);
  // A line found by search: `?at=` is when it started.
  const at = useSearchParams().get("at");
  useEffect(() => {
    if (at) {
      document.getElementById(focusedLine)?.scrollIntoView({ block: "center" });
    }
  }, [at, id]);
  const mine = note.ownerId === viewer.id;
  const place = placeOf(spaces, note);
  const crumbs =
    place.kind === "mine"
      ? [{ name: "My notes", href: "/my" }]
      : [
          {
            name: place.space?.name ?? note.spaceName ?? "Space",
            href: hrefOf({ spaceId: note.spaceId, folderId: null }),
          },
          ...(place.space
            ? pathTo(place.space, note.folderId).map((f) => ({
                name: f.name,
                href: hrefOf({ spaceId: note.spaceId, folderId: f.id }),
              }))
            : []),
        ];

  return (
    <>
      <NoteView
        note={note}
        viewerId={viewer.id}
        viewerName={viewer.name}
        focus={at}
        header={
          <span className="flex min-w-0 items-center gap-1.5">
            <Icon
              icon={placeIcon(
                place.kind,
                place.kind === "folder" && place.folder.restricted,
              )}
              size={14}
              className="shrink-0"
            />
            <span className="truncate">
              {crumbs.map((crumb, index) => (
                <span key={crumb.href}>
                  {index > 0 && " / "}
                  <Link href={crumb.href} className="hover:text-text">
                    {crumb.name}
                  </Link>
                </span>
              ))}
              {!mine && ` · ${note.ownerName}`}
            </span>
          </span>
        }
        tools={
          // "Not sorted yet" keeps changing, so it can't be moved or shared.
          mine && note.unsorted ? (
            <MarkdownMenu note={note} />
          ) : mine ? (
            <>
              <MoveMenu noteId={note.id} place={note} />
              <ShareMenu note={note} />
            </>
          ) : (
            <>
              <CopyPageLink noteId={note.id} />
              <MarkdownMenu note={note} />
            </>
          )
        }
      />
    </>
  );
}

function CopyPageLink({ noteId }: { noteId: string }) {
  const copy = useCopyText();
  return (
    <ToolbarButton
      icon={LinkIcon}
      title="Copy Link"
      onClick={() => copy(`${location.origin}/notes/${noteId}`, "Link copied")}
    />
  );
}

type Note = RouterOutputs["notes"]["get"];

/** Puts the note on the clipboard as Markdown, like the Mac's Copy as Markdown. */
function CopyMarkdownItem({
  note,
  transcript,
  close,
}: {
  note: Note;
  transcript: boolean;
  close: () => void;
}) {
  const copy = useCopyText();
  return (
    <MenuItem
      icon={FileText}
      onClick={() => {
        close();
        copy(
          noteMarkdown(note, transcript, window.location.origin),
          "Copied as Markdown",
        );
      }}
    >
      Copy as Markdown
    </MenuItem>
  );
}

/** For someone reading another person's note: copy it as Markdown, with or without the transcript. */
function MarkdownMenu({ note }: { note: Note }) {
  const [transcript, setTranscript] = useLinkTranscript();
  return (
    <Popover
      width={220}
      trigger={({ open, toggle }) => (
        <ToolbarButton
          icon={FileText}
          title="Copy as Markdown"
          active={open}
          onClick={toggle}
        />
      )}
    >
      {(close) => (
        <>
          <MenuItem
            checked={transcript}
            onClick={() => setTranscript(!transcript)}
          >
            Include transcript
          </MenuItem>
          <MenuSeparator />
          <CopyMarkdownItem note={note} transcript={transcript} close={close} />
        </>
      )}
    </Popover>
  );
}

/** Copy a link with the access chosen, and see or turn off the links already made. */
function ShareMenu({ note }: { note: Note }) {
  const noteId = note.id;
  const inSpace = note.spaceId !== null;
  const include = useLinkTranscript();
  const utils = api.useUtils();
  const toast = useToast();
  const copyText = useCopyText();
  const links = api.notes.links.useQuery({ id: noteId });
  const revoke = api.notes.revokeLink.useMutation({
    onMutate: async ({ token }) => {
      await utils.notes.links.cancel({ id: noteId });
      const previous = utils.notes.links.getData({ id: noteId });
      utils.notes.links.setData({ id: noteId }, (old) =>
        old?.map((l) => (l.id === token ? { ...l, revokedAt: new Date() } : l)),
      );
      return { previous };
    },
    onError: (_error, _input, context) => {
      utils.notes.links.setData({ id: noteId }, context?.previous);
      toast("Couldn't turn off the link");
    },
    onSettled: () => utils.notes.links.invalidate({ id: noteId }),
  });
  const live = (links.data ?? []).filter((l) => !l.revokedAt);

  return (
    <Popover
      width={300}
      trigger={({ open, toggle }) => (
        <button
          type="button"
          onClick={toggle}
          className={`bg-accent flex h-7 items-center gap-1.5 rounded-full px-3 font-medium text-white ${open ? "opacity-90" : "hover:opacity-90"}`}
        >
          <Icon icon={Share} size={13} />
          Share
        </button>
      )}
    >
      {(close) => (
        <>
          <CopyLinkItems
            noteId={noteId}
            inSpace={inSpace}
            close={close}
            include={include}
          />
          <MenuSeparator />
          <CopyMarkdownItem note={note} transcript={include[0]} close={close} />
          {live.length > 0 && (
            <>
              <MenuSeparator />
              <MenuLabel>Links that work now</MenuLabel>
              {live.map((link) => (
                <div
                  key={link.id}
                  className="flex h-7 items-center gap-2 rounded-md px-2"
                >
                  <span className="min-w-0 flex-1 truncate">
                    {accessLabels[link.access]}
                    {!link.transcript && (
                      <span className="text-text-2"> · no transcript</span>
                    )}
                  </span>
                  <button
                    type="button"
                    className="text-accent-text hover:underline"
                    onClick={() =>
                      copyText(`${location.origin}/s/${link.id}`, "Link copied")
                    }
                  >
                    Copy
                  </button>
                  <button
                    type="button"
                    className="text-text-2 hover:text-danger"
                    onClick={() =>
                      revoke.mutate({ id: noteId, token: link.id })
                    }
                  >
                    Turn Off
                  </button>
                </div>
              ))}
            </>
          )}
        </>
      )}
    </Popover>
  );
}
