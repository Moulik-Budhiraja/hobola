import "server-only";

import { readFile } from "node:fs/promises";
import path from "node:path";

/**
 * The apps' releases. A release job copies each Mac DMG and a Sparkle appcast
 * into the folder mounted at RELEASES_DIR: `appcast.xml` and
 * `releases/<name>.dmg`. The iPhone app is `releases/<name>.ipa` with an
 * install manifest beside it, and `ios.json` names the newest.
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

export type PhoneRelease = {
  version: string;
  date: Date | null;
  /** Where iOS reads what to install. */
  manifest: string;
  bytes: number;
};

/** The iPhone app to install, as `release-ios-locally.sh` left it. */
export async function latestPhoneRelease(): Promise<PhoneRelease | null> {
  try {
    const saved = JSON.parse(
      await readFile(path.join(releasesDir, "ios.json"), "utf8"),
    ) as Record<string, unknown>;
    const { version, date, manifest, bytes } = saved;
    if (typeof version !== "string" || typeof manifest !== "string") {
      return null;
    }
    // iOS only installs from a manifest served over HTTPS.
    if (
      !/^https:\/\/[a-z0-9.-]+\/releases\/[A-Za-z0-9._-]+\.plist$/.test(
        manifest,
      )
    ) {
      return null;
    }
    const when = typeof date === "string" ? new Date(date) : null;
    return {
      version,
      date: when && !Number.isNaN(when.getTime()) ? when : null,
      manifest,
      bytes: typeof bytes === "number" ? bytes : 0,
    };
  } catch {
    return null;
  }
}
