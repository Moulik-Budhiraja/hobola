import Link from "next/link";

import type { FolderNode } from "~/server/library";

/** The folders directly inside a space or folder. */
export function FolderGrid({
  spaceId,
  folders,
}: {
  spaceId: string;
  folders: FolderNode[];
}) {
  if (folders.length === 0) return null;
  return (
    <ul className="mb-8 flex flex-wrap gap-2">
      {folders.map((folder) => (
        <li key={folder.id}>
          <Link
            href={`/spaces/${spaceId}/folders/${folder.id}`}
            className="bg-card hover:bg-selection flex items-center gap-2 rounded-md px-3 py-2"
          >
            <svg
              width="14"
              height="12"
              viewBox="0 0 14 12"
              className="text-text-2"
              aria-hidden
            >
              <path
                d="M1 2.5A1.5 1.5 0 0 1 2.5 1h3l1.5 1.5h4.5A1.5 1.5 0 0 1 13 4v5.5a1.5 1.5 0 0 1-1.5 1.5h-9A1.5 1.5 0 0 1 1 9.5z"
                fill="none"
                stroke="currentColor"
                strokeWidth="1.2"
              />
            </svg>
            {folder.name}
          </Link>
        </li>
      ))}
    </ul>
  );
}
