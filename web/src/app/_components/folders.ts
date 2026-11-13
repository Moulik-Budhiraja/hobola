import type { FolderNode } from "~/server/library";

/** Folders in tree order with their depth, for indented lists. */
export function folderOptions(
  folders: FolderNode[],
  parentId: string | null = null,
  depth = 0,
) {
  const result: { folder: FolderNode; depth: number }[] = [];
  for (const folder of folders.filter((f) => f.parentId === parentId)) {
    result.push({ folder, depth });
    result.push(...folderOptions(folders, folder.id, depth + 1));
  }
  return result;
}

export function childrenOf(folders: FolderNode[], parentId: string | null) {
  return folders.filter((f) => f.parentId === parentId);
}

/**
 * Where in its space a folder can be moved, as the server allows: the top of
 * the space or any folder this person can see, but not itself or a folder
 * inside it.
 */
export function folderDestinations(folders: FolderNode[], folderId: string) {
  const inside = new Set([folderId]);
  for (const { folder } of folderOptions(folders, folderId)) {
    inside.add(folder.id);
  }
  return folderOptions(folders).filter(({ folder }) => !inside.has(folder.id));
}
