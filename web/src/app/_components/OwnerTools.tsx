"use client";

import { useRouter } from "next/navigation";
import { useState } from "react";

import type { SpaceSummary } from "~/server/library";
import { api } from "~/trpc/react";

import { folderOptions } from "./folders";

const accessLabels = {
  space: "People in the space",
  signedIn: "Anyone at proletic.co",
  public: "Anyone with the link",
} as const;

type Access = keyof typeof accessLabels;

/** Share links, moving and removing, for the note's owner. */
export function OwnerTools({
  noteId,
  spaceId,
  folderId,
  spaces,
}: {
  noteId: string;
  spaceId: string;
  folderId: string | null;
  spaces: SpaceSummary[];
}) {
  const router = useRouter();
  const [open, setOpen] = useState<"share" | "move" | null>(null);
  const [access, setAccess] = useState<Access>("space");
  const [copied, setCopied] = useState<string | null>(null);
  const utils = api.useUtils();
  const links = api.notes.links.useQuery(
    { id: noteId },
    { enabled: open === "share" },
  );
  const createLink = api.notes.createLink.useMutation({
    onSuccess: async ({ token }) => {
      await utils.notes.links.invalidate({ id: noteId });
      await copy(token);
    },
  });
  const revoke = api.notes.revokeLink.useMutation({
    onSuccess: () => utils.notes.links.invalidate({ id: noteId }),
  });
  const move = api.notes.move.useMutation({
    onSuccess: () => {
      setOpen(null);
      router.refresh();
    },
  });
  const remove = api.notes.remove.useMutation({
    onSuccess: () => router.push(`/spaces/${spaceId}`),
  });

  async function copy(token: string) {
    await navigator.clipboard.writeText(`${location.origin}/s/${token}`);
    setCopied(token);
    setTimeout(() => setCopied(null), 1500);
  }

  const live = (links.data ?? []).filter((l) => !l.revokedAt);

  return (
    <div className="relative flex items-center gap-4">
      <button
        className="text-text-2 hover:text-text"
        onClick={() => setOpen(open === "move" ? null : "move")}
      >
        Move
      </button>
      <button
        className="text-accent-text hover:underline"
        onClick={() => setOpen(open === "share" ? null : "share")}
      >
        Share
      </button>

      {open === "share" && (
        <Panel onClose={() => setOpen(null)}>
          <div className="flex flex-col gap-3">
            <div className="flex gap-2">
              <select
                value={access}
                onChange={(e) => setAccess(e.target.value as Access)}
                className="border-line bg-bg min-w-0 flex-1 rounded-md border px-2 py-1"
              >
                {Object.entries(accessLabels).map(([value, label]) => (
                  <option key={value} value={value}>
                    {label}
                  </option>
                ))}
              </select>
              <button
                className="bg-accent rounded-md px-3 py-1 font-medium text-white disabled:opacity-50"
                disabled={createLink.isPending}
                onClick={() => createLink.mutate({ id: noteId, access })}
              >
                Copy link
              </button>
            </div>
            {live.length > 0 && (
              <ul className="border-line flex flex-col border-t pt-2">
                {live.map((link) => (
                  <li
                    key={link.id}
                    className="flex items-center justify-between gap-3 py-1"
                  >
                    <span className="truncate">
                      {accessLabels[link.access]}
                    </span>
                    <span className="flex shrink-0 gap-3">
                      <button
                        className="text-accent-text hover:underline"
                        onClick={() => copy(link.id)}
                      >
                        {copied === link.id ? "Copied" : "Copy"}
                      </button>
                      <button
                        className="text-text-2 hover:text-danger"
                        onClick={() =>
                          revoke.mutate({ id: noteId, token: link.id })
                        }
                      >
                        Turn off
                      </button>
                    </span>
                  </li>
                ))}
              </ul>
            )}
          </div>
        </Panel>
      )}

      {open === "move" && (
        <Panel onClose={() => setOpen(null)}>
          <div className="flex flex-col gap-3">
            <select
              defaultValue={`${spaceId}:${folderId ?? ""}`}
              onChange={(e) => {
                const [space, folder] = e.target.value.split(":");
                move.mutate({
                  id: noteId,
                  spaceId: space!,
                  folderId: folder === "" ? null : (folder ?? null),
                });
              }}
              className="border-line bg-bg rounded-md border px-2 py-1"
            >
              {spaces.map((space) => (
                <optgroup key={space.id} label={space.name}>
                  <option value={`${space.id}:`}>{space.name}</option>
                  {folderOptions(space.folders).map(({ folder, depth }) => (
                    <option key={folder.id} value={`${space.id}:${folder.id}`}>
                      {"  ".repeat(depth + 1)}
                      {folder.name}
                    </option>
                  ))}
                </optgroup>
              ))}
            </select>
            <button
              className="text-danger self-start hover:underline"
              onClick={() => {
                if (
                  confirm(
                    "Remove this note from the space? It stays on your Mac.",
                  )
                ) {
                  remove.mutate({ id: noteId });
                }
              }}
            >
              Remove from space
            </button>
          </div>
        </Panel>
      )}
    </div>
  );
}

function Panel({
  children,
  onClose,
}: {
  children: React.ReactNode;
  onClose: () => void;
}) {
  return (
    <>
      <div className="fixed inset-0 z-10" onClick={onClose} />
      <div className="border-line bg-bg absolute top-8 right-0 z-20 w-[320px] max-w-[calc(100vw-32px)] rounded-lg border p-3 shadow-lg">
        {children}
      </div>
    </>
  );
}
