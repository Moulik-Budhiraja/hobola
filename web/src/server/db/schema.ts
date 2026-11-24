import { relations, sql } from "drizzle-orm";
import {
  type AnySQLiteColumn,
  index,
  primaryKey,
  sqliteTableCreator,
  uniqueIndex,
} from "drizzle-orm/sqlite-core";
import { type AdapterAccount } from "next-auth/adapters";

export const createTable = sqliteTableCreator((name) => `hobola_${name}`);

const id = () => crypto.randomUUID();

// MARK: - Auth.js

export const users = createTable("user", (d) => ({
  id: d.text({ length: 255 }).notNull().primaryKey().$defaultFn(id),
  name: d.text({ length: 255 }),
  email: d.text({ length: 255 }).notNull(),
  emailVerified: d.integer({ mode: "timestamp" }).default(sql`(unixepoch())`),
  image: d.text({ length: 255 }),
  /**
   * The secret this person's Mac and iPhone make the Mac's Bluetooth beacon
   * from. Made the first time a device asks, and again after one signs out.
   */
  beaconKey: d.text({ length: 64 }),
}));

export const usersRelations = relations(users, ({ many }) => ({
  accounts: many(accounts),
}));

export const accounts = createTable(
  "account",
  (d) => ({
    userId: d
      .text({ length: 255 })
      .notNull()
      .references(() => users.id),
    type: d.text({ length: 255 }).$type<AdapterAccount["type"]>().notNull(),
    provider: d.text({ length: 255 }).notNull(),
    providerAccountId: d.text({ length: 255 }).notNull(),
    refresh_token: d.text(),
    access_token: d.text(),
    expires_at: d.integer(),
    token_type: d.text({ length: 255 }),
    scope: d.text({ length: 255 }),
    id_token: d.text(),
    session_state: d.text({ length: 255 }),
  }),
  (t) => [
    primaryKey({ columns: [t.provider, t.providerAccountId] }),
    index("account_user_id_idx").on(t.userId),
  ],
);

export const accountsRelations = relations(accounts, ({ one }) => ({
  user: one(users, { fields: [accounts.userId], references: [users.id] }),
}));

export const sessions = createTable(
  "session",
  (d) => ({
    sessionToken: d.text({ length: 255 }).notNull().primaryKey(),
    userId: d
      .text({ length: 255 })
      .notNull()
      .references(() => users.id),
    expires: d.integer({ mode: "timestamp" }).notNull(),
  }),
  (t) => [index("session_user_id_idx").on(t.userId)],
);

export const sessionsRelations = relations(sessions, ({ one }) => ({
  user: one(users, { fields: [sessions.userId], references: [users.id] }),
}));

export const verificationTokens = createTable(
  "verification_token",
  (d) => ({
    identifier: d.text({ length: 255 }).notNull(),
    token: d.text({ length: 255 }).notNull(),
    expires: d.integer({ mode: "timestamp" }).notNull(),
  }),
  (t) => [primaryKey({ columns: [t.identifier, t.token] })],
);

// MARK: - Spaces

/** A shared place for notes. Only members can see it. */
export const spaces = createTable("space", (d) => ({
  id: d.text().notNull().primaryKey().$defaultFn(id),
  name: d.text().notNull(),
  createdById: d
    .text()
    .notNull()
    .references(() => users.id),
  createdAt: d
    .integer({ mode: "timestamp" })
    .notNull()
    .$defaultFn(() => new Date()),
}));

export type SpaceRole = "owner" | "member";

export const spaceMembers = createTable(
  "space_member",
  (d) => ({
    spaceId: d
      .text()
      .notNull()
      .references(() => spaces.id, { onDelete: "cascade" }),
    userId: d
      .text()
      .notNull()
      .references(() => users.id),
    role: d.text().$type<SpaceRole>().notNull(),
    createdAt: d
      .integer({ mode: "timestamp" })
      .notNull()
      .$defaultFn(() => new Date()),
  }),
  (t) => [
    primaryKey({ columns: [t.spaceId, t.userId] }),
    index("space_member_user_idx").on(t.userId),
  ],
);

/** An invite for someone who hasn't signed in yet. It becomes a membership when they do. */
export const spaceInvites = createTable(
  "space_invite",
  (d) => ({
    spaceId: d
      .text()
      .notNull()
      .references(() => spaces.id, { onDelete: "cascade" }),
    email: d.text().notNull(),
    invitedById: d
      .text()
      .notNull()
      .references(() => users.id),
    createdAt: d
      .integer({ mode: "timestamp" })
      .notNull()
      .$defaultFn(() => new Date()),
  }),
  (t) => [
    primaryKey({ columns: [t.spaceId, t.email] }),
    index("space_invite_email_idx").on(t.email),
  ],
);

/**
 * Folders nest to any depth. A folder with no parent is at the top of its
 * space. Everyone in the space sees a folder unless it's restricted, when
 * only its `folder_member`s do. A restricted folder hides everything inside
 * it, subfolders included, from everyone else.
 */
export const folders = createTable(
  "folder",
  (d) => ({
    id: d.text().notNull().primaryKey().$defaultFn(id),
    spaceId: d
      .text()
      .notNull()
      .references(() => spaces.id, { onDelete: "cascade" }),
    parentId: d
      .text()
      .references((): AnySQLiteColumn => folders.id, { onDelete: "cascade" }),
    name: d.text().notNull(),
    restricted: d.integer({ mode: "boolean" }).notNull().default(false),
    createdAt: d
      .integer({ mode: "timestamp" })
      .notNull()
      .$defaultFn(() => new Date()),
  }),
  (t) => [index("folder_space_idx").on(t.spaceId)],
);

/** Who can see a restricted folder. */
export const folderMembers = createTable(
  "folder_member",
  (d) => ({
    folderId: d
      .text()
      .notNull()
      .references(() => folders.id, { onDelete: "cascade" }),
    userId: d
      .text()
      .notNull()
      .references(() => users.id),
  }),
  (t) => [
    primaryKey({ columns: [t.folderId, t.userId] }),
    index("folder_member_user_idx").on(t.userId),
  ],
);

// MARK: - Notes

/** One transcript line. `speaker` is a handle in the note's people, or null when nobody was identified. */
export type TranscriptLine = {
  speaker: string | null;
  start: string;
  text: string;
  aside: boolean;
};

export type TranscriptConversation = {
  start: string;
  end: string;
  lines: TranscriptLine[];
};

/**
 * A copy of a note from someone's Mac. Every note syncs to its owner's My
 * notes, and is also visible to a space's members when it's in one. The audio
 * stays on the Mac.
 * `body` is Markdown in which people appear as `@S2` handles, resolved
 * through `note_person`.
 */
export const notes = createTable(
  "note",
  (d) => ({
    id: d.text().notNull().primaryKey().$defaultFn(id),
    ownerId: d
      .text()
      .notNull()
      .references(() => users.id),
    /** Which Mac and topic it came from, so republishing replaces it. */
    sourceKey: d.text().notNull(),
    /** Null while the note is only in its owner's My notes. */
    spaceId: d.text().references(() => spaces.id, { onDelete: "set null" }),
    folderId: d.text().references(() => folders.id, { onDelete: "set null" }),
    title: d.text().notNull(),
    body: d.text().notNull(),
    transcript: d
      .text({ mode: "json" })
      .$type<TranscriptConversation[]>()
      .notNull(),
    startedAt: d.integer({ mode: "timestamp" }).notNull(),
    endedAt: d.integer({ mode: "timestamp" }).notNull(),
    durationSeconds: d.integer().notNull(),
    publishedAt: d
      .integer({ mode: "timestamp" })
      .notNull()
      .$defaultFn(() => new Date()),
    updatedAt: d
      .integer({ mode: "timestamp" })
      .notNull()
      .$defaultFn(() => new Date()),
  }),
  (t) => [
    uniqueIndex("note_source_idx").on(t.ownerId, t.sourceKey),
    index("note_space_idx").on(t.spaceId, t.folderId),
  ],
);

export type LinkSource = "owner" | "claim";

/**
 * A person in a note. `label` is what the owner called them when they shared
 * it ("Jeffrey"), kept as a hint until they are linked to an account.
 */
export const notePeople = createTable(
  "note_person",
  (d) => ({
    noteId: d
      .text()
      .notNull()
      .references(() => notes.id, { onDelete: "cascade" }),
    handle: d.text().notNull(),
    label: d.text().notNull(),
    isOwner: d.integer({ mode: "boolean" }).notNull().default(false),
    memberId: d.text().references(() => users.id),
    /** Who linked them: the note's owner, or the person themselves. */
    linkedBy: d.text().$type<LinkSource>(),
    linkedAt: d.integer({ mode: "timestamp" }),
  }),
  (t) => [
    primaryKey({ columns: [t.noteId, t.handle] }),
    index("note_person_member_idx").on(t.memberId),
  ],
);

export type LinkAccess = "public" | "signedIn" | "space";

export const shareLinks = createTable(
  "share_link",
  (d) => ({
    /** The token in the URL. */
    id: d.text().notNull().primaryKey(),
    noteId: d
      .text()
      .notNull()
      .references(() => notes.id, { onDelete: "cascade" }),
    access: d.text().$type<LinkAccess>().notNull(),
    /** Whether the link shows the transcript, or only the note. */
    transcript: d.integer({ mode: "boolean" }).notNull().default(true),
    createdById: d
      .text()
      .notNull()
      .references(() => users.id),
    createdAt: d
      .integer({ mode: "timestamp" })
      .notNull()
      .$defaultFn(() => new Date()),
    revokedAt: d.integer({ mode: "timestamp" }),
  }),
  (t) => [index("share_link_note_idx").on(t.noteId)],
);

/**
 * The notes a link to a whole call shows, in order, such as a call that
 * dropped and was picked up again, which made a note each. A link to one
 * note has none, and `share_link.noteId` is its note. A call's link has a
 * row for each of its notes, the first being `share_link.noteId`.
 */
export const shareLinkNotes = createTable(
  "share_link_note",
  (d) => ({
    linkId: d
      .text()
      .notNull()
      .references(() => shareLinks.id, { onDelete: "cascade" }),
    noteId: d
      .text()
      .notNull()
      .references(() => notes.id, { onDelete: "cascade" }),
    position: d.integer().notNull(),
  }),
  (t) => [
    primaryKey({ columns: [t.linkId, t.noteId] }),
    index("share_link_note_note_idx").on(t.noteId),
  ],
);

export type DeviceKind = "mac" | "phone";

/** One tool in a Mac's catalog, as MCP lists it. */
export type AgentTool = {
  name: string;
  title?: string;
  description: string;
  inputSchema: Record<string, unknown>;
  annotations?: Record<string, unknown>;
};

/**
 * A Mac or iPhone signed in to the server. Only a hash of its token is kept.
 * One of a person's Macs is their home Mac, which transcribes what their
 * phone records.
 */
export const devices = createTable(
  "device",
  (d) => ({
    id: d.text().notNull().primaryKey().$defaultFn(id),
    userId: d
      .text()
      .notNull()
      .references(() => users.id),
    name: d.text().notNull(),
    kind: d.text().$type<DeviceKind>().notNull().default("mac"),
    home: d.integer({ mode: "boolean" }).notNull().default(false),
    tokenHash: d.text().notNull(),
    createdAt: d
      .integer({ mode: "timestamp" })
      .notNull()
      .$defaultFn(() => new Date()),
    lastUsedAt: d.integer({ mode: "timestamp" }),
    revokedAt: d.integer({ mode: "timestamp" }),
    /**
     * The tools a Mac offers AI apps, which the server lists for them and
     * relays their calls to. Null until the Mac sends them.
     */
    agentTools: d.text({ mode: "json" }).$type<AgentTool[]>(),
    agentToolsAt: d.integer({ mode: "timestamp" }),
  }),
  (t) => [
    uniqueIndex("device_token_idx").on(t.tokenHash),
    index("device_user_idx").on(t.userId),
  ],
);

/**
 * Audio a phone recorded, held until the owner's home Mac transcribes it.
 * The file is deleted once the Mac has it; the row stays so the phone can
 * show what happened to it.
 */
export const recordings = createTable(
  "recording",
  (d) => ({
    /** Made by the phone, so a retried upload replaces the same one. */
    id: d.text().notNull().primaryKey(),
    userId: d
      .text()
      .notNull()
      .references(() => users.id),
    /** The phone that recorded it. */
    deviceId: d
      .text()
      .notNull()
      .references(() => devices.id),
    startedAt: d.integer({ mode: "timestamp_ms" }).notNull(),
    durationSeconds: d.real().notNull(),
    bytes: d.integer().notNull(),
    uploadedAt: d
      .integer({ mode: "timestamp" })
      .notNull()
      .$defaultFn(() => new Date()),
    /** When the home Mac downloaded it, and which Mac that was. */
    claimedAt: d.integer({ mode: "timestamp" }),
    claimedBy: d.text().references(() => devices.id),
    /** When the Mac finished with it and the audio was deleted here. */
    processedAt: d.integer({ mode: "timestamp" }),
  }),
  (t) => [index("recording_user_idx").on(t.userId, t.processedAt)],
);

// MARK: - Connected apps

/**
 * An AI app that registered itself to sign people in through OAuth, such as
 * Claude or ChatGPT. Anyone can register one; it can do nothing until a
 * person approves it.
 */
export const oauthClients = createTable("oauth_client", (d) => ({
  id: d.text().notNull().primaryKey(),
  name: d.text().notNull(),
  redirectUris: d.text({ mode: "json" }).$type<string[]>().notNull(),
  createdAt: d
    .integer({ mode: "timestamp" })
    .notNull()
    .$defaultFn(() => new Date()),
}));

/** A code an approved app trades for tokens once, within minutes. Only its hash is kept. */
export const oauthCodes = createTable("oauth_code", (d) => ({
  codeHash: d.text().notNull().primaryKey(),
  clientId: d
    .text()
    .notNull()
    .references(() => oauthClients.id, { onDelete: "cascade" }),
  userId: d
    .text()
    .notNull()
    .references(() => users.id),
  redirectUri: d.text().notNull(),
  codeChallenge: d.text().notNull(),
  expiresAt: d.integer({ mode: "timestamp" }).notNull(),
}));

/**
 * An AI app someone connected, which acts as them through /mcp. Its tokens
 * work only there, never for the Mac's routes or the website's API.
 */
export const connectors = createTable(
  "connector",
  (d) => ({
    id: d.text().notNull().primaryKey().$defaultFn(id),
    userId: d
      .text()
      .notNull()
      .references(() => users.id),
    clientId: d
      .text()
      .notNull()
      .references(() => oauthClients.id),
    /** What the app calls itself, such as "Claude". */
    name: d.text().notNull(),
    createdAt: d
      .integer({ mode: "timestamp" })
      .notNull()
      .$defaultFn(() => new Date()),
    lastUsedAt: d.integer({ mode: "timestamp" }),
    revokedAt: d.integer({ mode: "timestamp" }),
  }),
  (t) => [index("connector_user_idx").on(t.userId)],
);

export type ConnectorTokenKind = "access" | "refresh";

/**
 * A connected app's access and refresh tokens, hashed. A refresh token is
 * kept after it's swapped for a new one, so using it again can be caught.
 */
export const connectorTokens = createTable(
  "connector_token",
  (d) => ({
    hash: d.text().notNull().primaryKey(),
    connectorId: d
      .text()
      .notNull()
      .references(() => connectors.id, { onDelete: "cascade" }),
    kind: d.text().$type<ConnectorTokenKind>().notNull(),
    expiresAt: d.integer({ mode: "timestamp" }).notNull(),
    /** When a refresh token was swapped for a new one. */
    usedAt: d.integer({ mode: "timestamp" }),
  }),
  (t) => [index("connector_token_connector_idx").on(t.connectorId)],
);
