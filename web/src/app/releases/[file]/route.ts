import { createReadStream } from "node:fs";
import { stat } from "node:fs/promises";
import path from "node:path";
import { Readable } from "node:stream";

import { releasesDir } from "~/server/releases";

const types: Record<string, string> = {
  ".dmg": "application/x-apple-diskimage",
  ".zip": "application/zip",
  ".delta": "application/octet-stream",
  // The iPhone app, and the manifest iOS reads to install it.
  ".ipa": "application/octet-stream",
  ".plist": "text/xml",
};

/** A release file. Names include the build, so each one never changes. */
export async function GET(
  _request: Request,
  { params }: { params: Promise<{ file: string }> },
) {
  const { file } = await params;
  const type = types[path.extname(file)];
  if (!type || !/^[A-Za-z0-9._-]+$/.test(file)) {
    return new Response("Not found", { status: 404 });
  }
  const filePath = path.join(releasesDir, "releases", file);
  const info = await stat(filePath).catch(() => null);
  if (!info?.isFile()) return new Response("Not found", { status: 404 });
  const stream = Readable.toWeb(createReadStream(filePath)) as ReadableStream;
  return new Response(stream, {
    headers: {
      "Content-Type": type,
      "Content-Length": String(info.size),
      "Content-Disposition": `attachment; filename="${file}"`,
      "Cache-Control": "public, max-age=31536000, immutable",
    },
  });
}
