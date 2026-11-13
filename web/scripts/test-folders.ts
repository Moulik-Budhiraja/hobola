// Checks that the places the website offers for moving a folder are exactly
// the ones `folders.move` accepts, and that nobody can move a folder they
// can't see or move one into a folder they can't see.
// `bun scripts/test-folders.ts`
import { folderDestinations } from "~/app/_components/folders";
import type { SpaceSummary } from "~/server/library";

import { check, finish, mutate, query, withServer } from "./harness";

await withServer(async ({ base, seeded }) => {
  const { ana, ben, dan } = seeded.users;
  const product = seeded.spaces.product;
  const spacesOf = async (token: string) =>
    (await query<SpaceSummary[]>(base, token, "spaces.list")).data;
  const move = (token: string | null, id: string, parentId: string | null) =>
    mutate(base, token, "folders.move", { id, parentId });

  console.log("What Ana is offered is what the server accepts");
  const space = (await spacesOf(ana.token)).find((s) => s.id === product)!;
  check(
    "Ana sees Roadmap, Q3, Launch, Finance and Archive, and not Hiring or Offers",
    space.folders
      .map((f) => f.name)
      .sort()
      .join() === "Archive,Finance,Launch,Q3,Roadmap",
    space.folders.map((f) => f.name),
  );
  let agreed = 0;
  const disagreed: string[] = [];
  for (const folder of space.folders) {
    const offered = new Set<string | null>([
      null,
      ...folderDestinations(space.folders, folder.id).map((d) => d.folder.id),
    ]);
    for (const parentId of [null, ...space.folders.map((f) => f.id)]) {
      const reply = await move(ana.token, folder.id, parentId);
      const accepted = reply.status === 200;
      if (accepted === offered.has(parentId)) agreed += 1;
      else disagreed.push(`${folder.name} into ${parentId ?? "the top"}`);
      // Back where it was, so every pair is tried from the same tree.
      if (accepted) await move(ana.token, folder.id, folder.parentId);
    }
  }
  check(
    `All ${agreed} pairs of folder and place agree`,
    disagreed.length === 0,
    disagreed,
  );
  const after = (await spacesOf(ana.token)).find((s) => s.id === product)!;
  check(
    "The tree is as it started",
    JSON.stringify(after.folders.map((f) => [f.id, f.parentId])) ===
      JSON.stringify(space.folders.map((f) => [f.id, f.parentId])),
  );
  const { roadmap, q3, launch, archive, hiring, offers } = seeded.folders;
  check(
    "A folder isn't offered itself or the folders inside it",
    folderDestinations(space.folders, roadmap)
      .map((d) => d.folder.id)
      .every((id) => ![roadmap, q3, launch].includes(id)),
  );
  check(
    "Into itself: refused",
    (await move(ana.token, roadmap, roadmap)).code === "BAD_REQUEST",
  );
  check(
    "Into a folder inside it: refused",
    (await move(ana.token, roadmap, launch)).code === "BAD_REQUEST",
  );

  console.log("Folders someone can't see");
  check(
    "Ana can't move a folder into restricted Hiring",
    (await move(ana.token, archive, hiring)).code === "NOT_FOUND",
  );
  check(
    "nor into Offers inside it",
    (await move(ana.token, archive, offers)).code === "NOT_FOUND",
  );
  check(
    "nor move Hiring itself",
    (await move(ana.token, hiring, null)).code === "NOT_FOUND",
  );
  check(
    "Dan, outside the space, can't move anything",
    (await move(dan.token, archive, roadmap)).code === "NOT_FOUND",
  );
  check(
    "Signed out, nothing moves",
    (await move(null, archive, roadmap)).code === "UNAUTHORIZED",
  );

  console.log("A move that is allowed");
  check(
    "Ben moves Archive into Roadmap / Q3",
    (await move(ben.token, archive, q3)).status === 200,
  );
  const moved = (await spacesOf(ana.token))
    .find((s) => s.id === product)!
    .folders.find((f) => f.id === archive);
  check("and Ana sees it there", moved?.parentId === q3, moved);
});
finish();
