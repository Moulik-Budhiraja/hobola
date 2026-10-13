"use client";

import Link from "next/link";
import { useRouter } from "next/navigation";
import { useState } from "react";

import { api } from "~/trpc/react";

import { InlineName } from "./Sidebar";

/** New folder, rename and delete, for a space or one of its folders. */
export function FolderActions({
  spaceId,
  folderId,
  parentHref,
  isOwner,
}: {
  spaceId: string;
  folderId: string | null;
  parentHref: string;
  isOwner: boolean;
}) {
  const router = useRouter();
  const [mode, setMode] = useState<"folder" | "rename" | null>(null);
  const done = () => {
    setMode(null);
    router.refresh();
  };
  const createFolder = api.folders.create.useMutation({
    onSuccess: ({ id }) => {
      setMode(null);
      router.push(`/spaces/${spaceId}/folders/${id}`);
      router.refresh();
    },
  });
  const renameFolder = api.folders.rename.useMutation({ onSuccess: done });
  const renameSpace = api.spaces.rename.useMutation({ onSuccess: done });
  const deleteFolder = api.folders.delete.useMutation({
    onSuccess: () => {
      router.push(parentHref);
      router.refresh();
    },
  });
  const deleteSpace = api.spaces.delete.useMutation({
    onSuccess: () => {
      router.push("/");
      router.refresh();
    },
  });
  const canEdit = folderId !== null || isOwner;

  if (mode) {
    return (
      <div className="w-[240px]">
        <InlineName
          placeholder={mode === "folder" ? "Folder name" : "New name"}
          onCancel={() => setMode(null)}
          onSubmit={(name) => {
            if (mode === "folder")
              createFolder.mutate({ spaceId, parentId: folderId, name });
            else if (folderId) renameFolder.mutate({ id: folderId, name });
            else renameSpace.mutate({ id: spaceId, name });
          }}
        />
      </div>
    );
  }
  return (
    <>
      <button
        className="text-text-2 hover:text-text"
        onClick={() => setMode("folder")}
      >
        New folder
      </button>
      {folderId === null && (
        <Link
          className="text-text-2 hover:text-text"
          href={`/spaces/${spaceId}/members`}
        >
          Members
        </Link>
      )}
      {canEdit && (
        <button
          className="text-text-2 hover:text-text"
          onClick={() => setMode("rename")}
        >
          Rename
        </button>
      )}
      {canEdit && (
        <button
          className="text-text-2 hover:text-danger"
          onClick={() => {
            if (folderId) {
              if (
                confirm(
                  "Delete this folder? Its notes and folders move up a level.",
                )
              ) {
                deleteFolder.mutate({ id: folderId });
              }
            } else if (
              confirm("Delete this space and every note in it, for everyone?")
            ) {
              deleteSpace.mutate({ id: spaceId });
            }
          }}
        >
          Delete
        </button>
      )}
    </>
  );
}
