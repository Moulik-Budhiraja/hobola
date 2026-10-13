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
