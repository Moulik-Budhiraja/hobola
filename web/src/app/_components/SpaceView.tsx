"use client";

import {
  FileText,
  Folder,
  FolderInput,
  FolderLock,
  FolderPlus,
  Lock,
  MoreHorizontal,
  Pencil,
  Trash2,
  Users,
} from "lucide-react";
import Link from "next/link";
import { useRouter } from "next/navigation";
import { useState } from "react";

import { api } from "~/trpc/react";

import {
  pathTo,
  useCreateFolder,
  useDeleteFolder,
  useDeleteSpace,
  useRenameFolder,
  useRenameSpace,
  useSetFolderAccess,
  type Space,
} from "./cache";
import { useTitle } from "./Boundary";
import { childrenOf } from "./folders";
import { MoveFolderList } from "./MoveMenu";
import { NoteList } from "./NoteList";
import { Page } from "./Page";
import { Missing } from "./Problem";
import {
  Icon,
  IconCircle,
  InlineName,
  MenuItem,
  MenuLabel,
  MenuSeparator,
  PageHeader,
  plural,
  Popover,
  ToolbarButton,
} from "./ui";
import { useViewer } from "./Viewer";

/** A space or one of its folders, laid out like the Mac's: counts, folders, then notes by day. */
export function SpaceView({
  spaceId,
  folderId,
}: {
  spaceId: string;
  folderId: string | null;
}) {
  const [spaces] = api.spaces.list.useSuspenseQuery();
  const space = spaces.find((s) => s.id === spaceId);
  const folder = space?.folders.find((f) => f.id === folderId);
  if (!space || (folderId && !folder)) {
    return (
      <Page>
        <Missing />
      </Page>
    );
  }
  return (
    <Contents key={folderId ?? spaceId} space={space} folderId={folderId} />
  );
}

function Contents({
  space,
  folderId,
}: {
  space: Space;
  folderId: string | null;
}) {
  const router = useRouter();
  const scope = { kind: "folder" as const, spaceId: space.id, folderId };
  const [notes] = api.notes.list.useSuspenseQuery(scope);
  const [renaming, setRenaming] = useState(false);
  const [adding, setAdding] = useState(false);
  // The More menu turns into the list of places while a folder is being moved.
  const [moving, setMoving] = useState(false);
  const createFolder = useCreateFolder();
  const renameFolder = useRenameFolder();
  const renameSpace = useRenameSpace();
  const deleteFolder = useDeleteFolder();
  const deleteSpace = useDeleteSpace();

  const folder = space.folders.find((f) => f.id === folderId);
  const path = pathTo(space, folder?.parentId ?? null);
  const children = childrenOf(space.folders, folderId);
  const people = new Set(notes.flatMap((n) => n.people)).size;
  const name = folder?.name ?? space.name;
  useTitle(name);
  const canEdit = folder !== undefined || space.role === "owner";
  const parentHref = folder?.parentId
    ? `/spaces/${space.id}/folders/${folder.parentId}`
    : folder
      ? `/spaces/${space.id}`
      : "/";

  return (
    <Page
      actions={
        <>
          {folder ? (
            <FolderAccess space={space} folderId={folder.id} />
          ) : (
            <Link
              href={`/spaces/${space.id}/members`}
              className="text-text-2 hover:text-text hover:bg-fill flex h-7 items-center gap-1.5 rounded-md px-2"
            >
              <Icon icon={Users} />
              Members
            </Link>
          )}
          <ToolbarButton
            icon={FolderPlus}
            title="New Folder"
            onClick={() => setAdding(true)}
          />
          {canEdit && (
            <Popover
              width={moving ? 300 : 200}
              onOpenChange={(open) => !open && setMoving(false)}
              trigger={({ open, toggle }) => (
                <ToolbarButton
                  icon={MoreHorizontal}
                  title="More"
                  active={open}
                  onClick={toggle}
                />
              )}
            >
              {(close) =>
                moving && folder ? (
                  <MoveFolderList
                    space={space}
                    folderId={folder.id}
                    close={close}
                  />
                ) : (
                  <>
                    <MenuItem
                      icon={Pencil}
                      onClick={() => {
                        close();
                        setRenaming(true);
                      }}
                    >
                      Rename…
                    </MenuItem>
                    {folder && (
                      <MenuItem
                        icon={FolderInput}
                        onClick={() => setMoving(true)}
                      >
                        Move…
                      </MenuItem>
                    )}
                    <MenuSeparator />
                    <MenuItem
                      icon={Trash2}
                      danger
                      onClick={() => {
                        close();
                        if (folder) {
                          if (
                            confirm(
                              `Delete “${folder.name}”? Its notes and folders move up a level.`,
                            )
                          ) {
                            router.push(parentHref);
                            deleteFolder.mutate({ id: folder.id });
                          }
                        } else if (
                          confirm(
                            `Delete “${space.name}” for everyone? Its notes go back to their owners' My notes.`,
                          )
                        ) {
                          router.push("/");
                          deleteSpace.mutate({ id: space.id });
                        }
                      }}
                    >
                      Delete {folder ? "Folder" : "Space"}…
                    </MenuItem>
                  </>
                )
              }
            </Popover>
          )}
        </>
      }
    >
      <PageHeader
        icon={folder ? (folder.restricted ? FolderLock : Folder) : Users}
        path={
          folder && (
            <>
              <Link href={`/spaces/${space.id}`} className="hover:underline">
                {space.name}
              </Link>
              {path.map((f) => (
                <span key={f.id}>
                  {" / "}
                  <Link
                    href={`/spaces/${space.id}/folders/${f.id}`}
                    className="hover:underline"
                  >
                    {f.name}
                  </Link>
                </span>
              ))}
            </>
          )
        }
        title={
          renaming ? (
            <InlineName
              placeholder="Name"
              initialValue={name}
              className="text-center font-serif text-[34px] leading-[1.15]"
              onCancel={() => setRenaming(false)}
              onSubmit={(value) => {
                setRenaming(false);
                if (folder) renameFolder.mutate({ id: folder.id, name: value });
                else renameSpace.mutate({ id: space.id, name: value });
              }}
            />
          ) : (
            name
          )
        }
        meta={[
          { icon: FileText, text: plural(notes.length, "note") },
          { icon: Users, text: plural(people, "person", "people") },
          {
            icon: Folder,
            text:
              children.length === 0
                ? "No folders"
                : plural(children.length, "folder"),
          },
        ]}
      />

      {(children.length > 0 || adding) && (
        <section className="mt-12 flex flex-col gap-1">
          <h2 className="text-text-2 px-2 pb-1 font-semibold">Folders</h2>
          {adding && (
            <div className="flex h-[52px] items-center gap-3 px-2">
              <IconCircle icon={Folder} />
              <InlineName
                placeholder="Folder name"
                className="font-semibold"
                onCancel={() => setAdding(false)}
                onSubmit={(value) => {
                  setAdding(false);
                  createFolder.mutate({
                    id: crypto.randomUUID(),
                    spaceId: space.id,
                    parentId: folderId,
                    name: value,
                  });
                }}
              />
            </div>
          )}
          {children.map((child) => (
            <FolderRow key={child.id} space={space} folderId={child.id} />
          ))}
        </section>
      )}

      <div className={children.length > 0 || adding ? "mt-8" : "mt-12"}>
        <NoteList scope={scope} here={{ spaceId: space.id, folderId }} />
      </div>
    </Page>
  );
}

function FolderRow({ space, folderId }: { space: Space; folderId: string }) {
  const utils = api.useUtils();
  const folder = space.folders.find((f) => f.id === folderId)!;
  return (
    <Link
      href={`/spaces/${space.id}/folders/${folder.id}`}
      onMouseEnter={() =>
        void utils.notes.list.prefetch({
          kind: "folder",
          spaceId: space.id,
          folderId: folder.id,
        })
      }
      className="hover:bg-fill flex h-[52px] items-center gap-3 rounded-lg px-2"
    >
      <IconCircle icon={folder.restricted ? FolderLock : Folder} />
      <span className="min-w-0 flex-1 truncate font-semibold">
        {folder.name}
      </span>
      {folder.noteCount > 0 && (
        <span className="text-text-2 tabular-nums">{folder.noteCount}</span>
      )}
    </Link>
  );
}

/** Who can see a folder: everyone in its space, or the members chosen. */
function FolderAccess({ space, folderId }: { space: Space; folderId: string }) {
  const viewer = useViewer();
  const access = api.folders.access.useQuery({ id: folderId });
  const members = api.spaces.members.useQuery({ id: space.id });
  const setAccess = useSetFolderAccess();
  const restricted = access.data?.restricted ?? false;
  const chosen = new Set(access.data?.memberIds ?? []);
  const joined = members.data?.joined ?? [];

  return (
    <Popover
      width={280}
      trigger={({ open, toggle }) => (
        <ToolbarButton
          icon={restricted ? Lock : Users}
          active={open}
          onClick={toggle}
        >
          {restricted ? plural(chosen.size, "person", "people") : "Everyone"}
        </ToolbarButton>
      )}
    >
      {() => (
        <>
          <MenuLabel>Who can see this folder</MenuLabel>
          <MenuItem
            icon={Users}
            checked={!restricted}
            onClick={() =>
              setAccess.mutate({
                id: folderId,
                restricted: false,
                memberIds: [],
              })
            }
          >
            Everyone in {space.name}
          </MenuItem>
          <MenuItem
            icon={Lock}
            checked={restricted}
            onClick={() =>
              !restricted &&
              setAccess.mutate({
                id: folderId,
                restricted: true,
                memberIds: [viewer.id],
              })
            }
          >
            Only people you choose
          </MenuItem>
          {restricted && (
            <>
              <MenuSeparator />
              <div className="max-h-[260px] overflow-y-auto">
                {joined.map((member) => {
                  const isViewer = member.id === viewer.id;
                  return (
                    <MenuItem
                      key={member.id}
                      checked={chosen.has(member.id)}
                      onClick={() => {
                        if (isViewer) return;
                        const next = new Set(chosen);
                        if (next.has(member.id)) next.delete(member.id);
                        else next.add(member.id);
                        setAccess.mutate({
                          id: folderId,
                          restricted: true,
                          memberIds: [...next],
                        });
                      }}
                    >
                      <span className={isViewer ? "text-text-2" : ""}>
                        {member.name ?? member.email}
                        {isViewer && " (you)"}
                      </span>
                    </MenuItem>
                  );
                })}
              </div>
            </>
          )}
        </>
      )}
    </Popover>
  );
}
