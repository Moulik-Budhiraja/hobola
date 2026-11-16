import "server-only";

import { z } from "zod/v4";

import { duration } from "~/app/_components/format";
import { writeNames } from "~/app/_components/markdown";
import { createCaller } from "~/server/api/root";
import { db } from "~/server/db";
import { recentNotes, type SpaceSummary } from "~/server/library";
import type { ConnectorUser } from "~/server/oauth";

import {
  accessLabels,
  clock,
  folderPaths,
  noteLine,
  placeOf,
  when,
} from "./format";
import { listMacs } from "./mac";
import {
  resolveFolder,
  resolveNoteId,
  resolvePerson,
  resolveSpace,
} from "./resolve";

// The tools an AI app gets for what lives on the server. Each one goes
// through the website's own tRPC procedures, as the connected person, so
// what an app can see and change is exactly what they can on the website.
// Device and connected-app management are left out on purpose.

export type ToolContext = {
  user: ConnectorUser;
  caller: ReturnType<typeof createCaller>;
  site: string;
};

type Annotations = {
  readOnlyHint: boolean;
  destructiveHint?: boolean;
  idempotentHint?: boolean;
  openWorldHint?: boolean;
};

export type ServerTool = {
  name: string;
  title: string;
  description: string;
  input: z.ZodObject;
  annotations: Annotations;
  run: (args: never, ctx: ToolContext) => Promise<string>;
};

function tool<S extends z.ZodObject>(definition: {
  name: string;
  title: string;
  description: string;
  input: S;
  annotations: Annotations;
  run: (args: z.output<S>, ctx: ToolContext) => Promise<string>;
}): ServerTool {
  return definition;
}

export function contextFor(user: ConnectorUser, site: string): ToolContext {
  const caller = createCaller({
    db,
    session: {
      user: {
        id: user.id,
        name: user.name,
        email: user.email,
        image: user.image,
      },
      expires: new Date(Date.now() + 60_000).toISOString(),
    },
    headers: new Headers(),
  });
  return { user, caller, site };
}

const read = { readOnlyHint: true, openWorldHint: false } as const;
const change = (destructive: boolean, idempotent: boolean) => ({
  readOnlyHint: false,
  destructiveHint: destructive,
  idempotentHint: idempotent,
  openWorldHint: false,
});

const noteArg = z
  .string()
  .describe(
    "The note: its ID, a link to it, W-1a2b3c4d as the Mac shows it, or T42 for a topic of yours that's on the server",
  );
const spaceArg = z.string().describe("The space's name or ID");
const folderArg = z
  .string()
  .describe(
    'The folder\'s ID, path ("Product / Roadmap / Q3" or "Roadmap/Q3") or name when only one folder has it',
  );
const nameArg = z.string().trim().min(1).max(120);

const spacesOf = (ctx: ToolContext) => ctx.caller.spaces.list();

async function folderIn(ctx: ToolContext, folder: string, space?: string) {
  const spaces = await spacesOf(ctx);
  const within = space ? resolveSpace(spaces, space) : undefined;
  return { spaces, ...resolveFolder(spaces, folder, within) };
}

const listNotes = tool({
  name: "list_notes",
  title: "List notes",
  description:
    "Notes newest first: everything the person can see (their own and their spaces'), only their own (scope: mine), or what's in a space or folder. Use search_notes to find notes by what's in them, and get_note to read one.",
  input: z.object({
    scope: z
      .enum(["all", "mine"])
      .optional()
      .describe(
        "all (default): every note they can see. mine: only notes they recorded.",
      ),
    space: spaceArg
      .optional()
      .describe("Only notes in this space (name or ID)"),
    folder: folderArg
      .optional()
      .describe("Only notes in this folder and the folders inside it"),
    since: z
      .string()
      .optional()
      .describe(
        "Only notes that started at or after this date or time (ISO 8601)",
      ),
    limit: z
      .number()
      .int()
      .min(1)
      .max(200)
      .optional()
      .describe("At most this many, default 30"),
  }),
  annotations: read,
  run: async (args, ctx) => {
    const spaces = await spacesOf(ctx);
    const paths = folderPaths(spaces);
    let list;
    let label;
    if (args.folder) {
      const within = args.space ? resolveSpace(spaces, args.space) : undefined;
      const { space, folder } = resolveFolder(spaces, args.folder, within);
      list = await ctx.caller.notes.list({
        kind: "folder",
        spaceId: space.id,
        folderId: folder.id,
      });
      label = paths.get(folder.id)!;
    } else if (args.space) {
      const space = resolveSpace(spaces, args.space);
      list = await ctx.caller.notes.list({
        kind: "folder",
        spaceId: space.id,
        folderId: null,
      });
      label = space.name;
    } else if (args.scope === "mine") {
      list = await ctx.caller.notes.list({ kind: "mine" });
      label = "your notes";
    } else {
      // The same rule as notes.list's recent notes, with room for `since`.
      list = await recentNotes(ctx.user.id, 500);
      label = "all notes you can see";
    }
    if (args.since) {
      const since = new Date(args.since);
      if (Number.isNaN(since.getTime()))
        return "since isn't a date. Use ISO 8601, like 2026-11-01.";
      list = list.filter((n) => n.startedAt >= since);
    }
    const limit = args.limit ?? 30;
    const shown = list.slice(0, limit);
    if (shown.length === 0)
      return `No notes in ${label}${args.since ? ` since ${args.since}` : ""}.`;
    return [
      `${shown.length}${list.length > shown.length ? ` of ${list.length}${list.length >= 500 ? "+" : ""}` : ""} notes in ${label}, newest first:`,
      ...shown.map((n) => noteLine(n, ctx.user.id, spaces, paths)),
    ].join("\n");
  },
});

const searchNotes = tool({
  name: "search_notes",
  title: "Search notes",
  description:
    "Searches every note the person can see by title, people and text, and the transcripts for lines that were said. Returns matching notes with a snippet, and matching lines grouped by note. Use get_note with an ID to read a note in full.",
  input: z.object({
    query: z.string().min(1).max(200).describe("Words to look for"),
  }),
  annotations: read,
  run: async (args, ctx) => {
    const [results, spaces] = await Promise.all([
      ctx.caller.notes.search({ query: args.query }),
      spacesOf(ctx),
    ]);
    const paths = folderPaths(spaces);
    if (results.notes.length === 0 && results.said.length === 0) {
      return `Nothing matches "${args.query}".`;
    }
    const out: string[] = [];
    if (results.notes.length > 0) {
      out.push(`## Notes (${results.notes.length})`);
      for (const note of results.notes) {
        out.push(noteLine(note, ctx.user.id, spaces, paths));
        if (note.snippet) out.push(`  > ${note.snippet}`);
      }
    }
    if (results.said.length > 0) {
      out.push("", "## Said");
      for (const group of results.said) {
        out.push(
          `**${group.note.title}** · ${when(group.note.startedAt)} · id: ${group.note.id}`,
        );
        for (const line of group.lines) {
          out.push(
            `  - ${clock(line.start)} ${line.speaker ?? "Someone"}: ${line.text}`,
          );
        }
        if (group.more > 0) out.push(`  - …and ${group.more} more lines`);
      }
    }
    return out.join("\n");
  },
});

const maxLines = 400;

const getNote = tool({
  name: "get_note",
  title: "Read a note",
  description:
    "One note in full: when, who was there (with their @S handles), where it's filed, its text with names filled in, and, when asked, its transcript with numbered lines. Long transcripts come in ranges of up to 400 lines.",
  input: z.object({
    note: noteArg,
    transcript: z
      .boolean()
      .optional()
      .describe("Include the transcript (default false)"),
    from_line: z
      .number()
      .int()
      .min(1)
      .optional()
      .describe("First transcript line to include (1-based)"),
    to_line: z
      .number()
      .int()
      .min(1)
      .optional()
      .describe("Last transcript line to include"),
  }),
  annotations: read,
  run: async (args, ctx) => {
    const id = await resolveNoteId(ctx.user.id, args.note);
    const [note, spaces] = await Promise.all([
      ctx.caller.notes.get({ id }),
      spacesOf(ctx),
    ]);
    const mine = note.ownerId === ctx.user.id;
    const lines = note.transcript.flatMap((c) => c.lines);
    const out = [
      `# ${note.title}`,
      `ID: ${note.id}`,
      `Link: ${ctx.site}/notes/${note.id}`,
      `When: ${when(note.startedAt)} to ${when(note.endedAt)} (${duration(note.durationSeconds)})`,
      `Recorded by: ${mine ? "you" : note.ownerName}`,
      `Filed in: ${placeOf(note, spaces)}`,
    ];
    const topic = /:(\d+)$/.exec(note.sourceKey);
    if (mine && topic) out.push(`On your Mac: T${topic[1]}`);
    out.push("", "People:");
    for (const person of note.people) {
      const facts: string[] = [];
      if (person.fullName !== person.name) facts.push(person.fullName);
      if (person.memberId === ctx.user.id) facts.push("you");
      if (person.isOwner) facts.push("recorded it");
      else if (person.memberId)
        facts.push(
          person.linkedBy === "claim"
            ? "claimed their account"
            : "linked to their account",
        );
      else facts.push("not linked to an account");
      out.push(`- @${person.handle} ${person.name} (${facts.join(", ")})`);
    }
    if (note.people.length === 0) out.push("- nobody identified");
    out.push(
      "",
      "## Note",
      "",
      writeNames(note.body, note.people) || "(empty)",
      "",
      "## Transcript",
      "",
    );
    if (!args.transcript) {
      out.push(
        `${lines.length} lines in ${note.transcript.length} conversation${note.transcript.length === 1 ? "" : "s"}. Call get_note with transcript: true to read them.`,
      );
      return out.join("\n");
    }
    const from = args.from_line ?? 1;
    const to = Math.min(
      args.to_line ?? from + maxLines - 1,
      from + maxLines - 1,
      lines.length,
    );
    if (lines.length === 0) {
      out.push("No transcript.");
      return out.join("\n");
    }
    if (from > lines.length) {
      out.push(`There are only ${lines.length} lines.`);
      return out.join("\n");
    }
    const nameOf = (handle: string | null) =>
      note.people.find((p) => p.handle === handle)?.name ?? "Unknown";
    out.push(
      `Lines ${from}–${to} of ${lines.length}. Times are UTC; (aside) marks speech that wasn't part of the conversation.`,
    );
    let number = 0;
    note.transcript.forEach((conversation, index) => {
      let headed = note.transcript.length === 1;
      for (const line of conversation.lines) {
        number += 1;
        if (number < from || number > to) continue;
        if (!headed) {
          out.push(
            `— Conversation ${index + 1}, ${when(conversation.start)} —`,
          );
          headed = true;
        }
        out.push(
          `[${number}] ${clock(line.start)} ${nameOf(line.speaker)}${line.aside ? " (aside)" : ""}: ${line.text}`,
        );
      }
    });
    if (to < lines.length)
      out.push(
        `…${lines.length - to} more lines. Ask for from_line: ${to + 1}.`,
      );
    return out.join("\n");
  },
});

const listSpaces = tool({
  name: "list_spaces",
  title: "List spaces",
  description:
    "The spaces the person is in, with their role, folders (as a tree, with IDs and who can see restricted ones), note counts, members and pending invites.",
  input: z.object({}),
  annotations: read,
  run: async (_args, ctx) => {
    const [spaces, people] = await Promise.all([
      spacesOf(ctx),
      ctx.caller.spaces.people(),
    ]);
    if (spaces.length === 0)
      return "You aren't in any spaces. Notes stay in My notes until moved to a space.";
    const nameOf = (id: string) => {
      const p = people.find((m) => m.id === id);
      return p ? (p.name ?? p.email) : id;
    };
    const out: string[] = [];
    for (const space of spaces) {
      const members = await ctx.caller.spaces.members({ id: space.id });
      out.push(
        `## ${space.name}`,
        `id: ${space.id} · you are ${space.role === "owner" ? "an owner" : "a member"} · ${space.noteCount} note${space.noteCount === 1 ? "" : "s"} at the top`,
      );
      out.push(
        `Members: ${members.joined.map((m) => `${m.name ?? m.email} <${m.email}>${m.role === "owner" ? " (owner)" : ""}${m.id === ctx.user.id ? " (you)" : ""}`).join(", ")}`,
      );
      if (members.invited.length > 0)
        out.push(`Invited, not signed in yet: ${members.invited.join(", ")}`);
      out.push(...(await folderTree(ctx, space, nameOf)));
      out.push("");
    }
    return out.join("\n").trim();
  },
});

async function folderTree(
  ctx: ToolContext,
  space: SpaceSummary,
  nameOf: (id: string) => string,
) {
  if (space.folders.length === 0) return ["Folders: none"];
  const out = ["Folders:"];
  const walk = async (parentId: string | null, depth: number) => {
    for (const folder of space.folders.filter((f) => f.parentId === parentId)) {
      let access = "";
      if (folder.restricted) {
        const { memberIds } = await ctx.caller.folders.access({
          id: folder.id,
        });
        access = ` · only ${memberIds.map(nameOf).join(", ")} can see it`;
      }
      out.push(
        `${"  ".repeat(depth)}- ${folder.name} (id: ${folder.id} · ${folder.noteCount} note${folder.noteCount === 1 ? "" : "s"}${access})`,
      );
      await walk(folder.id, depth + 1);
    }
  };
  await walk(null, 0);
  return out;
}

const listPeople = tool({
  name: "list_people",
  title: "List people",
  description:
    "Everyone who has signed in to Hobola (the people who can be invited to spaces or given access to folders), with their emails and IDs.",
  input: z.object({}),
  annotations: read,
  run: async (_args, ctx) => {
    const people = await ctx.caller.spaces.people();
    return people
      .map(
        (p) =>
          `- ${p.name ?? "(no name)"} <${p.email}> · id: ${p.id}${p.id === ctx.user.id ? " (you)" : ""}`,
      )
      .join("\n");
  },
});

const listShareLinks = tool({
  name: "list_share_links",
  title: "List a note's share links",
  description:
    "The share links made for one of the person's own notes, live and revoked.",
  input: z.object({ note: noteArg }),
  annotations: read,
  run: async (args, ctx) => {
    const id = await resolveNoteId(ctx.user.id, args.note);
    const links = await ctx.caller.notes.links({ id });
    if (links.length === 0) return "This note has no share links.";
    return links
      .map(
        (l) =>
          `- ${ctx.site}/s/${l.id} · for ${accessLabels[l.access]} · ${l.transcript ? "with" : "without"} the transcript · made ${when(l.createdAt)}${l.revokedAt ? ` · revoked ${when(l.revokedAt)}` : ""}`,
      )
      .join("\n");
  },
});

const createShareLink = tool({
  name: "create_share_link",
  title: "Make a share link",
  description:
    "Makes a link to one of the person's own notes, or returns the live one with the same settings. access: space (people who can see where the note is filed; it must be in a space), signedIn (anyone signed in to Hobola) or public (anyone with the link).",
  input: z.object({
    note: noteArg,
    access: z.enum(["space", "signedIn", "public"]),
    transcript: z
      .boolean()
      .optional()
      .describe("Whether the link shows the transcript too (default true)"),
  }),
  annotations: change(false, true),
  run: async (args, ctx) => {
    const id = await resolveNoteId(ctx.user.id, args.note);
    const { token } = await ctx.caller.notes.createLink({
      id,
      access: args.access,
      transcript: args.transcript ?? true,
    });
    return `${ctx.site}/s/${token} (for ${accessLabels[args.access]}, ${args.transcript === false ? "without" : "with"} the transcript)`;
  },
});

const revokeShareLink = tool({
  name: "revoke_share_link",
  title: "Revoke a share link",
  description:
    "Turns off a share link to one of the person's own notes. It stops working for everyone.",
  input: z.object({
    note: noteArg,
    link: z.string().describe("The link, or the token at its end"),
  }),
  annotations: change(true, true),
  run: async (args, ctx) => {
    const id = await resolveNoteId(ctx.user.id, args.note);
    const token = /\/s\/([^/?#\s]+)/.exec(args.link)?.[1] ?? args.link.trim();
    const links = await ctx.caller.notes.links({ id });
    if (!links.some((l) => l.id === token))
      return `That link isn't one of this note's. ${links.length} links: call list_share_links.`;
    await ctx.caller.notes.revokeLink({ id, token });
    return "Revoked. The link no longer opens the note.";
  },
});

const moveNote = tool({
  name: "move_note",
  title: "Move a note",
  description:
    'Files one of the person\'s own notes in a space, or a folder in it, which shares it with everyone who can see there. space: "My notes" (or null) takes it out of every space so only they see it.',
  input: z.object({
    note: noteArg,
    space: z
      .string()
      .nullable()
      .describe(
        'The space\'s name or ID, or "My notes" or null for only the owner',
      ),
    folder: folderArg
      .optional()
      .describe("A folder in that space; leave out for the top of the space"),
  }),
  annotations: change(false, true),
  run: async (args, ctx) => {
    const id = await resolveNoteId(ctx.user.id, args.note);
    const spaces = await spacesOf(ctx);
    if (args.space === null || /^my ?notes$/i.test(args.space.trim())) {
      await ctx.caller.notes.move({ id, spaceId: null, folderId: null });
      return "Moved to My notes only. Nobody else sees it now, except through share links.";
    }
    const space = resolveSpace(spaces, args.space);
    const folder = args.folder
      ? resolveFolder(spaces, args.folder, space).folder
      : null;
    await ctx.caller.notes.move({
      id,
      spaceId: space.id,
      folderId: folder?.id ?? null,
    });
    return `Moved to ${folder ? folderPaths(spaces).get(folder.id) : space.name}.`;
  },
});

const claimPerson = tool({
  name: "claim_person_in_note",
  title: "Claim yourself in a note",
  description:
    "Marks the connected person as one of the people in someone else's note (say they are @S3), so it shows their name and their own Mac learns their voice. claimed: false undoes their own claim. Only people not linked to an account yet can be claimed.",
  input: z.object({
    note: noteArg,
    handle: z
      .string()
      .describe("The person's handle in the note, like S3 or @S3"),
    claimed: z
      .boolean()
      .optional()
      .describe("true (default) to claim, false to undo"),
  }),
  annotations: change(false, true),
  run: async (args, ctx) => {
    const id = await resolveNoteId(ctx.user.id, args.note);
    const handle = args.handle.trim().replace(/^@/, "");
    await ctx.caller.notes.claim({ id, handle, claimed: args.claimed ?? true });
    return args.claimed === false
      ? `You're no longer @${handle} in this note.`
      : `You're now @${handle} in this note.`;
  },
});

const createSpace = tool({
  name: "create_space",
  title: "Make a space",
  description:
    "Makes a space, with the person as its owner. Invite people with invite_to_space.",
  input: z.object({ name: nameArg }),
  annotations: change(false, false),
  run: async (args, ctx) => {
    const space = await ctx.caller.spaces.create({ name: args.name });
    return `Made ${args.name} (id: ${space.id}).`;
  },
});

const renameSpace = tool({
  name: "rename_space",
  title: "Rename a space",
  description: "Renames a space. Only its owners can.",
  input: z.object({ space: spaceArg, name: nameArg }),
  annotations: change(false, true),
  run: async (args, ctx) => {
    const space = resolveSpace(await spacesOf(ctx), args.space);
    await ctx.caller.spaces.rename({ id: space.id, name: args.name });
    return `Renamed ${space.name} to ${args.name}.`;
  },
});

const deleteSpace = tool({
  name: "delete_space",
  title: "Delete a space",
  description:
    "Deletes a space and its folders for everyone. Its notes aren't deleted: they go back to their owners' My notes. Only owners can. Confirm with the person first.",
  input: z.object({ space: spaceArg }),
  annotations: change(true, true),
  run: async (args, ctx) => {
    const space = resolveSpace(await spacesOf(ctx), args.space);
    await ctx.caller.spaces.delete({ id: space.id });
    return `Deleted ${space.name}. Its notes are back in their owners' My notes.`;
  },
});

const invite = tool({
  name: "invite_to_space",
  title: "Invite to a space",
  description:
    "Adds someone to a space by email. If they haven't signed in to Hobola yet, they join when they first do. Only owners can invite.",
  input: z.object({ space: spaceArg, email: z.string().email() }),
  annotations: change(false, true),
  run: async (args, ctx) => {
    const space = resolveSpace(await spacesOf(ctx), args.space);
    await ctx.caller.spaces.invite({ id: space.id, email: args.email });
    const people = await ctx.caller.spaces.people();
    return people.some((p) => p.email === args.email.toLowerCase())
      ? `Added ${args.email} to ${space.name}.`
      : `Invited ${args.email} to ${space.name}. They join when they first sign in.`;
  },
});

const cancelInvite = tool({
  name: "cancel_space_invite",
  title: "Cancel an invite",
  description:
    "Cancels an invite to someone who hasn't signed in yet. Only owners can.",
  input: z.object({ space: spaceArg, email: z.string() }),
  annotations: change(true, true),
  run: async (args, ctx) => {
    const space = resolveSpace(await spacesOf(ctx), args.space);
    await ctx.caller.spaces.cancelInvite({
      id: space.id,
      email: args.email.trim().toLowerCase(),
    });
    return `Cancelled the invite to ${args.email}.`;
  },
});

const personArg = z.string().describe("The person's name, email or ID");

const removeMember = tool({
  name: "remove_space_member",
  title: "Remove from a space",
  description:
    "Removes someone from a space; they stop seeing its notes. Owners can remove anyone; anyone can remove themselves (leave). A space keeps at least one owner.",
  input: z.object({ space: spaceArg, person: personArg }),
  annotations: change(true, true),
  run: async (args, ctx) => {
    const space = resolveSpace(await spacesOf(ctx), args.space);
    const { joined } = await ctx.caller.spaces.members({ id: space.id });
    const person = resolvePerson(joined, args.person);
    await ctx.caller.spaces.removeMember({ id: space.id, userId: person.id });
    return person.id === ctx.user.id
      ? `You left ${space.name}.`
      : `Removed ${person.name ?? person.email} from ${space.name}.`;
  },
});

const setRole = tool({
  name: "set_space_role",
  title: "Change a member's role",
  description:
    "Makes a member of a space an owner, or an owner a member. Only owners can. A space keeps at least one owner.",
  input: z.object({
    space: spaceArg,
    person: personArg,
    role: z.enum(["owner", "member"]),
  }),
  annotations: change(false, true),
  run: async (args, ctx) => {
    const space = resolveSpace(await spacesOf(ctx), args.space);
    const { joined } = await ctx.caller.spaces.members({ id: space.id });
    const person = resolvePerson(joined, args.person);
    await ctx.caller.spaces.setRole({
      id: space.id,
      userId: person.id,
      role: args.role,
    });
    return `${person.name ?? person.email} is now ${args.role === "owner" ? "an owner" : "a member"} of ${space.name}.`;
  },
});

const createFolder = tool({
  name: "create_folder",
  title: "Make a folder",
  description:
    "Makes a folder in a space, at the top or inside another folder. Everyone in the space sees it until its access is restricted.",
  input: z.object({
    space: spaceArg,
    name: nameArg,
    parent: folderArg
      .optional()
      .describe("The folder to put it in; leave out for the top of the space"),
  }),
  annotations: change(false, false),
  run: async (args, ctx) => {
    const spaces = await spacesOf(ctx);
    const space = resolveSpace(spaces, args.space);
    const parent = args.parent
      ? resolveFolder(spaces, args.parent, space).folder
      : null;
    const folder = await ctx.caller.folders.create({
      spaceId: space.id,
      parentId: parent?.id ?? null,
      name: args.name,
    });
    return `Made ${[parent ? folderPaths(spaces).get(parent.id) : space.name, args.name].join(" / ")} (id: ${folder.id}).`;
  },
});

const spaceHint = spaceArg
  .optional()
  .describe("The space it's in, when the folder's name isn't enough");

const renameFolder = tool({
  name: "rename_folder",
  title: "Rename a folder",
  description: "Renames a folder.",
  input: z.object({ folder: folderArg, name: nameArg, space: spaceHint }),
  annotations: change(false, true),
  run: async (args, ctx) => {
    const { folder } = await folderIn(ctx, args.folder, args.space);
    await ctx.caller.folders.rename({ id: folder.id, name: args.name });
    return `Renamed ${folder.name} to ${args.name}.`;
  },
});

const moveFolder = tool({
  name: "move_folder",
  title: "Move a folder",
  description:
    "Moves a folder, with everything in it, inside another folder of the same space, or to the top of the space (parent: null).",
  input: z.object({
    folder: folderArg,
    parent: folderArg
      .nullable()
      .describe("The folder to move it into, or null for the top of the space"),
    space: spaceHint,
  }),
  annotations: change(false, true),
  run: async (args, ctx) => {
    const { spaces, space, folder } = await folderIn(
      ctx,
      args.folder,
      args.space,
    );
    const parent = args.parent
      ? resolveFolder(spaces, args.parent, space).folder
      : null;
    await ctx.caller.folders.move({
      id: folder.id,
      parentId: parent?.id ?? null,
    });
    return `Moved ${folder.name} to ${parent ? folderPaths(spaces).get(parent.id) : `the top of ${space.name}`}.`;
  },
});

const deleteFolder = tool({
  name: "delete_folder",
  title: "Delete a folder",
  description:
    "Deletes a folder. Nothing in it is lost: its notes and folders move up to its parent (or the top of the space).",
  input: z.object({ folder: folderArg, space: spaceHint }),
  annotations: change(true, true),
  run: async (args, ctx) => {
    const { folder } = await folderIn(ctx, args.folder, args.space);
    await ctx.caller.folders.delete({ id: folder.id });
    return `Deleted ${folder.name}. What was in it moved up a level.`;
  },
});

const setFolderAccess = tool({
  name: "set_folder_access",
  title: "Set who sees a folder",
  description:
    "Opens a folder to everyone in its space (restricted: false), or restricts it, and everything inside it, to some of the space's members. The person making the change always stays in. This replaces the current list.",
  input: z.object({
    folder: folderArg,
    restricted: z.boolean(),
    people: z
      .array(personArg)
      .max(200)
      .optional()
      .describe(
        "Who can see it when restricted: names, emails or IDs of the space's members",
      ),
    space: spaceHint,
  }),
  annotations: change(true, true),
  run: async (args, ctx) => {
    const { space, folder } = await folderIn(ctx, args.folder, args.space);
    const { joined } = await ctx.caller.spaces.members({ id: space.id });
    const chosen = args.restricted
      ? (args.people ?? []).map((p) => resolvePerson(joined, p))
      : [];
    await ctx.caller.folders.setAccess({
      id: folder.id,
      restricted: args.restricted,
      memberIds: chosen.map((p) => p.id),
    });
    if (!args.restricted)
      return `Everyone in ${space.name} can see ${folder.name} now.`;
    const { memberIds } = await ctx.caller.folders.access({ id: folder.id });
    const names = memberIds.map((id) => {
      const p = joined.find((m) => m.id === id);
      return p ? (p.name ?? p.email) : id;
    });
    return `Only ${names.join(", ")} can see ${folder.name} now.`;
  },
});

const listMacsTool = tool({
  name: "list_macs",
  title: "List Macs",
  description:
    "The person's Macs signed in to Hobola, which are online now, and which one the Mac tools (speakers, topics, transcripts on the Mac) go to. Pass a Mac's ID (or a name only one Mac has) as `mac` to a Mac tool to use another one.",
  input: z.object({}),
  annotations: read,
  run: (_args, ctx) => listMacs(ctx.user.id),
});

export const serverTools: ServerTool[] = [
  searchNotes,
  listNotes,
  getNote,
  listSpaces,
  listPeople,
  listMacsTool,
  listShareLinks,
  moveNote,
  claimPerson,
  createShareLink,
  revokeShareLink,
  createSpace,
  renameSpace,
  deleteSpace,
  invite,
  cancelInvite,
  removeMember,
  setRole,
  createFolder,
  renameFolder,
  moveFolder,
  deleteFolder,
  setFolderAccess,
];

export function jsonSchema(input: z.ZodObject) {
  const schema: Record<string, unknown> = z.toJSONSchema(input, {
    io: "input",
  });
  delete schema.$schema;
  return schema;
}
