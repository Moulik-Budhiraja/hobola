// Scratch copy only, not in the repo. Fills an empty local database with a
// test account, a Mac token, two spaces with folders, a few teammates and
// some of their notes. Safe to run again: fixed IDs, INSERT OR IGNORE.
//   DATABASE_URL=file:... LOCAL_MAC_TOKEN=... bun scripts/local-seed.ts
import { createClient } from "@libsql/client";
import { createHash } from "node:crypto";

const url = process.env.DATABASE_URL;
const token = process.env.LOCAL_MAC_TOKEN;
if (!url || !token) throw new Error("DATABASE_URL and LOCAL_MAC_TOKEN must be set");

const db = createClient({ url });
const hash = (t: string) => createHash("sha256").update(t).digest("hex");
const now = Math.floor(Date.now() / 1000);
const run = (sql: string, args: (string | number | null)[] = []) =>
  db.execute({ sql, args });

// People. dev-user is the account the Mac signs in as.
const people = [
  ["dev-user", "Dev User", "dev@proletic.co"],
  ["user-jeffrey", "Jeffrey Chen", "jeffrey@proletic.co"],
  ["user-sam", "Sam Rivera", "sam@proletic.co"],
  ["user-priya", "Priya Natarajan", "priya@proletic.co"],
] as const;
for (const [id, name, email] of people) {
  if (process.env.LOCAL_SEED_MINIMAL === "1" && id !== "dev-user") continue;
  await run(
    "INSERT OR IGNORE INTO hobola_user (id, name, email) VALUES (?, ?, ?)",
    [id, name, email],
  );
}

// The Mac's device. Only the hash is stored, like the real server.
await run(
  `INSERT OR IGNORE INTO hobola_device (id, userId, name, kind, home, tokenHash, createdAt)
   VALUES ('device-dev-mac', 'dev-user', 'Dev Mac', 'mac', 1, ?, ?)`,
  [hash(token), now],
);

// `reset.sh --empty`: only the account and its Mac, so the app stays signed in.
if (process.env.LOCAL_SEED_MINIMAL === "1") {
  console.log("Seeded local notes server (account and token only)");
  db.close();
  process.exit(0);
}

// Spaces and memberships.
const spaces = [
  ["space-proletic", "Proletic"],
  ["space-reading", "Reading Group"],
] as const;
for (const [id, name] of spaces) {
  await run(
    "INSERT OR IGNORE INTO hobola_space (id, name, createdById, createdAt) VALUES (?, ?, 'dev-user', ?)",
    [id, name, now],
  );
}
const memberships = [
  ["space-proletic", "dev-user", "owner"],
  ["space-proletic", "user-jeffrey", "member"],
  ["space-proletic", "user-sam", "member"],
  ["space-proletic", "user-priya", "member"],
  ["space-reading", "dev-user", "owner"],
  ["space-reading", "user-priya", "member"],
] as const;
for (const [spaceId, userId, role] of memberships) {
  await run(
    "INSERT OR IGNORE INTO hobola_space_member (spaceId, userId, role, createdAt) VALUES (?, ?, ?, ?)",
    [spaceId, userId, role, now],
  );
}

// Folders. Leadership is restricted to dev-user and Jeffrey.
const folders = [
  ["folder-hobola", "space-proletic", null, "Hobola", 0],
  ["folder-design", "space-proletic", "folder-hobola", "Design", 0],
  ["folder-standups", "space-proletic", null, "Standups", 0],
  ["folder-leadership", "space-proletic", null, "Leadership", 1],
  ["folder-2026", "space-reading", null, "2026", 0],
] as const;
for (const [id, spaceId, parentId, name, restricted] of folders) {
  await run(
    "INSERT OR IGNORE INTO hobola_folder (id, spaceId, parentId, name, restricted, createdAt) VALUES (?, ?, ?, ?, ?, ?)",
    [id, spaceId, parentId, name, restricted, now],
  );
}
for (const userId of ["dev-user", "user-jeffrey"]) {
  await run(
    "INSERT OR IGNORE INTO hobola_folder_member (folderId, userId) VALUES ('folder-leadership', ?)",
    [userId],
  );
}

// A few notes teammates shared, so spaces and folders have something in them.
type Line = [handle: string | null, offsetSeconds: number, text: string];
async function note(
  id: string,
  ownerId: string,
  spaceId: string,
  folderId: string | null,
  title: string,
  body: string,
  hoursAgo: number,
  lines: Line[],
  who: [handle: string, label: string, isOwner: boolean, memberId: string | null][],
) {
  const start = now - hoursAgo * 3600;
  const duration = (lines.at(-1)?.[1] ?? 0) + 20;
  const iso = (s: number) => new Date(s * 1000).toISOString();
  const transcript = [
    {
      start: iso(start),
      end: iso(start + duration),
      lines: lines.map(([speaker, offset, text]) => ({
        speaker,
        start: iso(start + offset),
        text,
        aside: false,
      })),
    },
  ];
  await run(
    `INSERT OR IGNORE INTO hobola_note
       (id, ownerId, sourceKey, spaceId, folderId, title, body, transcript,
        startedAt, endedAt, durationSeconds, publishedAt, updatedAt)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
    [
      id,
      ownerId,
      `seed:${id}`,
      spaceId,
      folderId,
      title,
      body,
      JSON.stringify(transcript),
      start,
      start + duration,
      duration,
      now,
      now,
    ],
  );
  for (const [handle, label, isOwner, memberId] of who) {
    await run(
      `INSERT OR IGNORE INTO hobola_note_person (noteId, handle, label, isOwner, memberId, linkedBy, linkedAt)
       VALUES (?, ?, ?, ?, ?, ?, ?)`,
      [id, handle, label, isOwner ? 1 : 0, memberId, memberId ? "owner" : null, memberId ? now : null],
    );
  }
}

await note(
  "note-seed-sync",
  "user-jeffrey",
  "space-proletic",
  "folder-hobola",
  "Sync server cleanup",
  "## Decisions\n\n- @S1 will move the copy refresh off the main thread.\n- @S2 checks the library endpoint for slow queries.\n\n## Next\n\n- Profile the menu bar during a sync.",
  26,
  [
    ["S1", 0, "Let's look at why the app stalls when it syncs."],
    ["S2", 14, "I think it's the copy refresh, it rebuilds every note."],
    ["S1", 31, "Then we only fetch the ones whose version changed."],
    ["S2", 52, "I'll check the library endpoint too."],
  ],
  [
    ["S1", "Jeffrey", true, "user-jeffrey"],
    ["S2", "Dev", false, "dev-user"],
  ],
);
await note(
  "note-seed-design",
  "user-priya",
  "space-proletic",
  "folder-design",
  "Spaces sidebar review",
  "## Notes\n\n- @S1 wants folders collapsed by default.\n- @S3 asked for note counts next to each folder.",
  50,
  [
    ["S1", 0, "Folders should start collapsed."],
    ["S3", 9, "Can we show how many notes are in each one?"],
    [null, 21, "Yeah, the server already sends counts."],
  ],
  [
    ["S1", "Priya", true, "user-priya"],
    ["S3", "Sam", false, "user-sam"],
  ],
);
await note(
  "note-seed-standup",
  "user-sam",
  "space-proletic",
  "folder-standups",
  "Thursday standup",
  "- @S1 is finishing the iPhone upload retry.\n- @S4 is on the release checklist.",
  5,
  [
    ["S1", 0, "Upload retries are nearly done."],
    ["S4", 11, "I'm working through the release checklist."],
  ],
  [
    ["S1", "Sam", true, "user-sam"],
    ["S4", "Jeffrey", false, "user-jeffrey"],
  ],
);
await note(
  "note-seed-reading",
  "user-priya",
  "space-reading",
  "folder-2026",
  "Book club: chapter 3",
  "We talked about chapter 3 and picked the next book.",
  120,
  [
    ["S1", 0, "Chapter three was the best so far."],
    ["S2", 8, "Agreed. Next one's on the list."],
  ],
  [
    ["S1", "Priya", true, "user-priya"],
    ["S2", "Dev", false, "dev-user"],
  ],
);

console.log("Seeded local notes server");
db.close();
