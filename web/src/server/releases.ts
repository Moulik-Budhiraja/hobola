import "server-only";

import { readFile } from "node:fs/promises";
import path from "node:path";

/**
 * The Mac app's releases. A release job copies each DMG and a Sparkle
 * appcast into the folder mounted at RELEASES_DIR: `appcast.xml` and
 * `releases/<name>.dmg`.
 */
export const releasesDir =
  process.env.RELEASES_DIR ?? path.join(process.cwd(), ".releases");

export async function appcast() {
  try {
    return await readFile(path.join(releasesDir, "appcast.xml"), "utf8");
  } catch {
    return null;
  }
}

export type Release = {
  version: string;
  build: number;
  date: Date | null;
  url: string;
  bytes: number;
  minimumSystemVersion: string | null;
};

/** The newest release in the appcast, by build number. */
export async function latestRelease(): Promise<Release | null> {
  const xml = await appcast();
  if (!xml) return null;
  const releases: Release[] = [];
  for (const [, item] of xml.matchAll(/<item>([\s\S]*?)<\/item>/g)) {
    const tag = (name: string) =>
      new RegExp(`<${name}>([^<]*)</${name}>`).exec(item!)?.[1]?.trim() ?? null;
    const attribute = (name: string) =>
      new RegExp(`<enclosure[^>]*\\s${name}="([^"]*)"`).exec(item!)?.[1] ??
      null;
    const url = attribute("url");
    const build = Number(tag("sparkle:version"));
    if (!url || !Number.isFinite(build)) continue;
    const date = tag("pubDate");
    releases.push({
      version: tag("sparkle:shortVersionString") ?? String(build),
      build,
      date: date ? new Date(date) : null,
      url,
      bytes: Number(attribute("length") ?? 0),
      minimumSystemVersion: tag("sparkle:minimumSystemVersion"),
    });
  }
  return releases.sort((a, b) => b.build - a.build)[0] ?? null;
}
