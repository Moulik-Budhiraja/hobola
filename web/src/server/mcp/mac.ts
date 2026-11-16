import "server-only";

import { and, eq, isNull } from "drizzle-orm";

import { db } from "~/server/db";
import { type AgentTool, devices } from "~/server/db/schema";
import { callMac, isOnline, lastSeen, type RelayResult } from "~/server/relay";

import { when } from "./format";

// Tools that live on someone's Mac, such as their speakers and topics. The
// Mac sends its catalog; /mcp lists it next to the server's own tools and
// relays each call to the Mac.

export const offlineMessage =
  "Your Mac isn't connected right now: Hobola must be running and signed in on it, and the Mac awake.";

type Mac = {
  id: string;
  name: string;
  home: boolean;
  tools: AgentTool[] | null;
  toolsAt: Date | null;
  lastUsedAt: Date | null;
};

async function macsOf(userId: string): Promise<Mac[]> {
  const rows = await db
    .select({
      id: devices.id,
      name: devices.name,
      home: devices.home,
      tools: devices.agentTools,
      toolsAt: devices.agentToolsAt,
      lastUsedAt: devices.lastUsedAt,
    })
    .from(devices)
    .where(
      and(
        eq(devices.userId, userId),
        eq(devices.kind, "mac"),
        isNull(devices.revokedAt),
      ),
    );
  return rows;
}

const recency = (mac: Mac) =>
  lastSeen(mac.id) ??
  Math.max(mac.toolsAt?.getTime() ?? 0, mac.lastUsedAt?.getTime() ?? 0);

/** The Mac whose tools are listed: the home Mac, else the one seen last, among those with tools. */
function chosenMac(macs: Mac[]) {
  const withTools = macs.filter((m) => m.tools && m.tools.length > 0);
  return (
    withTools.find((m) => m.home) ??
    withTools.sort((a, b) => recency(b) - recency(a))[0] ??
    null
  );
}

const macArgument = {
  type: "string",
  description:
    "Which Mac to use, by name or ID from list_macs, when the person has several. Leave out for their usual Mac.",
};

/** The chosen Mac's tools, as MCP lists them, each with an optional `mac` argument. */
export async function macTools(userId: string, taken: Set<string>) {
  const mac = chosenMac(await macsOf(userId));
  if (!mac) return [];
  return mac
    .tools!.filter((t) => !taken.has(t.name))
    .map((t) => {
      const schema = { type: "object", ...t.inputSchema } as Record<
        string,
        unknown
      >;
      const properties = (schema.properties ?? {}) as Record<string, unknown>;
      return {
        name: t.name,
        ...(t.title ? { title: t.title } : {}),
        description: t.description,
        inputSchema: {
          ...schema,
          properties: { ...properties, mac: macArgument },
        },
        ...(t.annotations ? { annotations: t.annotations } : {}),
      };
    });
}

export type MacCall = { found: false } | { found: true; result: RelayResult };

/** Relays a call to a Mac tool, or `found: false` when no Mac has that tool. */
export async function callMacTool(
  userId: string,
  name: string,
  args: Record<string, unknown>,
  app: string,
): Promise<MacCall> {
  const macs = await macsOf(userId);
  const has = (m: Mac) => !!m.tools?.some((t) => t.name === name);
  if (!macs.some(has)) return { found: false };
  const { mac: wanted, ...rest } = args;
  let target: Mac | undefined;
  if (typeof wanted === "string" && wanted.trim()) {
    const text = wanted.trim().toLowerCase();
    // Names aren't unique, so a name must match one Mac; IDs always do.
    const byId = macs.filter((m) => m.id.toLowerCase() === text);
    const exact = macs.filter((m) => m.name.toLowerCase() === text);
    const prefix = macs.filter((m) => m.name.toLowerCase().startsWith(text));
    const matches = byId.length ? byId : exact.length ? exact : prefix;
    if (matches.length === 0) {
      return error(
        `No Mac called ${wanted}. Your Macs: ${macs.map(described).join(", ")}.`,
      );
    }
    if (matches.length > 1) {
      return error(
        `${wanted} could be ${matches.map(described).join(" or ")}. Pass the Mac's ID as mac.`,
      );
    }
    target = matches[0]!;
    if (!has(target)) {
      return error(
        `${target.name} doesn't have ${name}. Its Hobola may need an update.`,
      );
    }
  } else {
    const chosen = chosenMac(macs);
    target =
      chosen && has(chosen)
        ? chosen
        : macs.filter(has).sort((a, b) => recency(b) - recency(a))[0];
  }
  if (!target || !isOnline(target.id)) {
    const other = macs.find((m) => m !== target && has(m) && isOnline(m.id));
    return error(
      offlineMessage +
        (other
          ? ` ${other.name} is online: pass mac: "${other.id}" to use it.`
          : ""),
    );
  }
  return {
    found: true,
    result: await callMac(target.id, { tool: name, arguments: rest, app }),
  };
}

/** `Studio (ID 1a2b…)`, for telling Macs with the same name apart. */
const described = (mac: Mac) => `${mac.name} (ID ${mac.id})`;

const error = (text: string): MacCall => ({
  found: true,
  result: { text, isError: true },
});

/** The person's Macs, for list_macs. */
export async function listMacs(userId: string) {
  const macs = await macsOf(userId);
  if (macs.length === 0) {
    return "No Macs are signed in to Hobola. Mac tools need Hobola running and signed in on a Mac.";
  }
  const chosen = chosenMac(macs);
  const lines = macs.map((mac) => {
    const facts = [isOnline(mac.id) ? "online now" : "offline"];
    if (mac.home) facts.push("home Mac");
    if (mac === chosen) facts.push("Mac tools go here");
    else if (!mac.tools?.length) facts.push("no tools for AI apps yet");
    const seen = lastSeen(mac.id) ?? mac.lastUsedAt?.getTime();
    if (!isOnline(mac.id) && seen)
      facts.push(`last seen ${when(new Date(seen))}`);
    return `- ${mac.name} · ID ${mac.id} · ${facts.join(" · ")}`;
  });
  return lines.join("\n");
}
