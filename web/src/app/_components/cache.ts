"use client";

import { useQueryClient } from "@tanstack/react-query";
import { getQueryKey } from "@trpc/react-query";

import { api, type RouterInputs, type RouterOutputs } from "~/trpc/react";

import { useToast } from "./Toast";
import { useViewer } from "./Viewer";

// Changes show in every cached list and the sidebar as soon as they're made.
// If the server refuses one it rolls back, and a toast says what didn't happen.

export type NoteItem = RouterOutputs["notes"]["list"][number];
export type NoteScope = RouterInputs["notes"]["list"];
export type Spaces = RouterOutputs["spaces"]["list"];
export type Space = Spaces[number];
export type Folder = Space["folders"][number];
type Utils = ReturnType<typeof api.useUtils>;

export type Place = { spaceId: string | null; folderId: string | null };

/** Where a note is filed, named from the spaces this person can see. */
export function placeOf(spaces: Spaces, place: Place) {
  if (!place.spaceId) return { kind: "mine" as const, name: "My notes" };
  const space = spaces.find((s) => s.id === place.spaceId);
  const folder = space?.folders.find((f) => f.id === place.folderId);
  if (folder)
    return { kind: "folder" as const, name: folder.name, space, folder };
  return { kind: "space" as const, name: space?.name ?? "Space", space };
}

export function hrefOf(place: Place) {
  if (!place.spaceId) return "/my";
  return place.folderId
    ? `/spaces/${place.spaceId}/folders/${place.folderId}`
    : `/spaces/${place.spaceId}`;
}

/** The folders from the top of the space down to this one. */
export function pathTo(space: Space, folderId: string | null) {
  const path: Folder[] = [];
  let next = folderId;
  while (next && path.length < 64) {
    const folder = space.folders.find((f) => f.id === next);
    if (!folder) break;
    path.unshift(folder);
    next = folder.parentId;
  }
  return path;
}

/** Whether a list shows a note: a folder's list holds the folders inside it too. */
function inScope(
  scope: NoteScope,
  note: NoteItem,
  viewerId: string,
  spaces: Spaces | undefined,
) {
  if (scope.kind === "recent") return true;
  if (scope.kind === "mine") return note.ownerId === viewerId;
  if (note.spaceId !== scope.spaceId) return false;
  if (scope.folderId === null) return true;
  const space = spaces?.find((s) => s.id === scope.spaceId);
  if (!space) return note.folderId === scope.folderId;
  return pathTo(space, note.folderId).some((f) => f.id === scope.folderId);
}

function count(spaces: Spaces, place: Place, by: number): Spaces {
  return spaces.map((space) =>
    space.id !== place.spaceId
      ? space
      : place.folderId
        ? {
            ...space,
            folders: space.folders.map((f) =>
              f.id === place.folderId
                ? { ...f, noteCount: Math.max(0, f.noteCount + by) }
                : f,
            ),
          }
        : { ...space, noteCount: Math.max(0, space.noteCount + by) },
  );
}

/** Moves a note between My notes, spaces and folders. */
export function useMoveNote() {
  const utils = api.useUtils();
  const queryClient = useQueryClient();
  const viewer = useViewer();
  const toast = useToast();
  const listKey = getQueryKey(api.notes.list);
  return api.notes.move.useMutation({
    onMutate: async (input) => {
      const to: Place = {
        spaceId: input.spaceId,
        folderId: input.spaceId ? input.folderId : null,
      };
      await Promise.all([
        utils.notes.list.cancel(),
        utils.notes.get.cancel({ id: input.id }),
        utils.spaces.list.cancel(),
      ]);
      const lists = queryClient.getQueriesData<NoteItem[]>({
        queryKey: listKey,
      });
      const note = utils.notes.get.getData({ id: input.id });
      const spaces = utils.spaces.list.getData();
      const item = lists
        .flatMap(([, data]) => data ?? [])
        .find((n) => n.id === input.id);
      if (item) {
        const moved = { ...item, ...to };
        for (const [key, data] of lists) {
          const scope = (key[1] as { input?: NoteScope } | undefined)?.input;
          if (!data || !scope) continue;
          const rest = data.filter((n) => n.id !== input.id);
          queryClient.setQueryData(
            key,
            inScope(scope, moved, viewer.id, spaces)
              ? [...rest, moved].sort(
                  (a, b) =>
                    new Date(b.startedAt).getTime() -
                    new Date(a.startedAt).getTime(),
                )
              : rest,
          );
        }
      }
      if (note) utils.notes.get.setData({ id: input.id }, { ...note, ...to });
      const from = item ?? note;
      if (spaces && from) {
        utils.spaces.list.setData(
          undefined,
          count(count(spaces, from, -1), to, 1),
        );
      }
      return { lists, note, spaces };
    },
    onError: (_error, input, context) => {
      for (const [key, data] of context?.lists ?? []) {
        queryClient.setQueryData(key, data);
      }
      if (context?.note)
        utils.notes.get.setData({ id: input.id }, context.note);
      if (context?.spaces) utils.spaces.list.setData(undefined, context.spaces);
      toast("Couldn't move the note");
    },
    onSettled: (_data, _error, input) => {
      void utils.notes.list.invalidate();
      void utils.spaces.list.invalidate();
      void utils.notes.get.invalidate({ id: input.id });
    },
  });
}

/**
 * Optimistic handlers for a change to the spaces and folders in the sidebar.
 * `failure` is what the toast says when the server refuses it.
 */
function patchSpaces<Input>(
  utils: Utils,
  toast: (text: string) => void,
  failure: string,
  patch: (spaces: Spaces, input: Input) => Spaces,
) {
  return {
    onMutate: async (input: Input) => {
      await utils.spaces.list.cancel();
      const previous = utils.spaces.list.getData();
      if (previous)
        utils.spaces.list.setData(undefined, patch(previous, input));
      return { previous };
    },
    onError: (
      _error: unknown,
      _input: Input,
      context?: { previous?: Spaces },
    ) => {
      if (context?.previous) {
        utils.spaces.list.setData(undefined, context.previous);
      }
      toast(failure);
    },
    onSettled: () => utils.spaces.list.invalidate(),
  };
}

function updateFolder(
  spaces: Spaces,
  id: string,
  change: (folder: Folder) => Folder,
) {
  return spaces.map((space) => ({
    ...space,
    folders: space.folders.map((f) => (f.id === id ? change(f) : f)),
  }));
}

export function useCreateSpace() {
  const utils = api.useUtils();
  return api.spaces.create.useMutation(
    patchSpaces(
      utils,
      useToast(),
      "Couldn't make the space",
      (spaces, input: { id?: string; name: string }) =>
        [
          ...spaces,
          {
            id: input.id ?? crypto.randomUUID(),
            name: input.name,
            role: "owner" as const,
            noteCount: 0,
            folders: [],
          },
        ].sort((a, b) => a.name.localeCompare(b.name)),
    ),
  );
}

export function useRenameSpace() {
  const utils = api.useUtils();
  return api.spaces.rename.useMutation(
    patchSpaces(
      utils,
      useToast(),
      "Couldn't rename the space",
      (spaces, input: { id: string; name: string }) =>
        spaces.map((s) => (s.id === input.id ? { ...s, name: input.name } : s)),
    ),
  );
}

export function useDeleteSpace() {
  const utils = api.useUtils();
  const handlers = patchSpaces(
    utils,
    useToast(),
    "Couldn't delete the space",
    (spaces, input: { id: string }) => spaces.filter((s) => s.id !== input.id),
  );
  return api.spaces.delete.useMutation({
    ...handlers,
    onSettled: () => {
      void handlers.onSettled();
      void utils.notes.list.invalidate();
    },
  });
}

export function useCreateFolder() {
  const utils = api.useUtils();
  return api.folders.create.useMutation(
    patchSpaces(
      utils,
      useToast(),
      "Couldn't make the folder",
      (
        spaces,
        input: {
          id?: string;
          spaceId: string;
          parentId: string | null;
          name: string;
        },
      ) =>
        spaces.map((space) =>
          space.id !== input.spaceId
            ? space
            : {
                ...space,
                folders: [
                  ...space.folders,
                  {
                    id: input.id ?? crypto.randomUUID(),
                    name: input.name,
                    parentId: input.parentId,
                    restricted: false,
                    noteCount: 0,
                  },
                ].sort((a, b) => a.name.localeCompare(b.name)),
              },
        ),
    ),
  );
}

export function useRenameFolder() {
  const utils = api.useUtils();
  return api.folders.rename.useMutation(
    patchSpaces(
      utils,
      useToast(),
      "Couldn't rename the folder",
      (spaces, input: { id: string; name: string }) =>
        updateFolder(spaces, input.id, (f) => ({ ...f, name: input.name })),
    ),
  );
}

/**
 * Moves a folder under another one in its space, or to the top. The sidebar
 * and the folder's own page change at once. Lists of notes, which hold the
 * folders inside them, follow when the server has answered.
 */
export function useMoveFolder() {
  const utils = api.useUtils();
  const handlers = patchSpaces(
    utils,
    useToast(),
    "Couldn't move the folder",
    (spaces, input: { id: string; parentId: string | null }) =>
      updateFolder(spaces, input.id, (f) => ({
        ...f,
        parentId: input.parentId,
      })),
  );
  return api.folders.move.useMutation({
    ...handlers,
    onSettled: () => {
      void handlers.onSettled();
      void utils.notes.list.invalidate();
    },
  });
}

/** Deletes a folder. What was in it moves up to its parent. */
export function useDeleteFolder() {
  const utils = api.useUtils();
  const handlers = patchSpaces(
    utils,
    useToast(),
    "Couldn't delete the folder",
    (spaces, input: { id: string }) =>
      spaces.map((space) => {
        const folder = space.folders.find((f) => f.id === input.id);
        if (!folder) return space;
        const moved = count(
          [space],
          { spaceId: space.id, folderId: folder.parentId },
          folder.noteCount,
        )[0]!;
        return {
          ...moved,
          folders: moved.folders
            .filter((f) => f.id !== input.id)
            .map((f) =>
              f.parentId === input.id ? { ...f, parentId: folder.parentId } : f,
            ),
        };
      }),
  );
  return api.folders.delete.useMutation({
    ...handlers,
    onSettled: () => {
      void handlers.onSettled();
      void utils.notes.list.invalidate();
    },
  });
}

/** Opens a folder to its whole space, or restricts it to some members. */
export function useSetFolderAccess() {
  const utils = api.useUtils();
  const viewer = useViewer();
  const toast = useToast();
  return api.folders.setAccess.useMutation({
    onMutate: async (input) => {
      await Promise.all([
        utils.spaces.list.cancel(),
        utils.folders.access.cancel({ id: input.id }),
      ]);
      const spaces = utils.spaces.list.getData();
      const access = utils.folders.access.getData({ id: input.id });
      if (spaces) {
        utils.spaces.list.setData(
          undefined,
          updateFolder(spaces, input.id, (f) => ({
            ...f,
            restricted: input.restricted,
          })),
        );
      }
      utils.folders.access.setData(
        { id: input.id },
        {
          restricted: input.restricted,
          memberIds: input.restricted
            ? [...new Set([viewer.id, ...input.memberIds])]
            : [],
        },
      );
      return { spaces, access };
    },
    onError: (_error, input, context) => {
      if (context?.spaces) utils.spaces.list.setData(undefined, context.spaces);
      if (context?.access) {
        utils.folders.access.setData({ id: input.id }, context.access);
      }
      toast("Couldn't change who can see the folder");
    },
    onSettled: (_data, _error, input) => {
      void utils.spaces.list.invalidate();
      void utils.folders.access.invalidate({ id: input.id });
    },
  });
}
