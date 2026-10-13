import { readFile } from "node:fs/promises";
import { join } from "node:path";
import { ImageResponse } from "next/og";

import { duration, initial } from "~/app/_components/format";
import { linkPreview, type Person } from "~/server/library";

// The card a share link unfurls into. Public links show the start of the
// note; every other link shows only its title and that it's private.

export const size = { width: 1200, height: 630 };
export const contentType = "image/png";
export const alt = "A note shared from Hobola";

// The dark theme's colours from globals.css.
const color = {
  bg: "#1e1e1e",
  text: "rgba(255, 255, 255, 0.85)",
  text2: "rgba(255, 255, 255, 0.55)",
  text3: "rgba(255, 255, 255, 0.25)",
};
const personHues = [
  "#30d158",
  "#bf5af2",
  "#ff375f",
  "#64d2ff",
  "#7d7aff",
  "#ac8e68",
  "#66d4cf",
];

function personHue(key: string) {
  let hash = 0;
  for (const char of key) hash = (hash * 31 + char.charCodeAt(0)) | 0;
  return personHues[Math.abs(hash) % 7]!;
}

// The card is made once for everyone, so it can't use the reader's timezone.
// The team's is the best guess.
const timeZone = process.env.TZ ?? "America/Los_Angeles";

/** "Mon 12 Oct, 1:16 AM", with the year when it isn't this one. */
function when(date: Date) {
  const year = (d: Date) =>
    d.toLocaleDateString("en-GB", { year: "numeric", timeZone });
  const day = date.toLocaleDateString("en-GB", {
    weekday: "short",
    day: "numeric",
    month: "short",
    year: year(date) === year(new Date()) ? undefined : "numeric",
    timeZone,
  });
  const time = date.toLocaleTimeString("en-US", {
    hour: "numeric",
    minute: "2-digit",
    timeZone,
  });
  return `${day.replace(",", "")}, ${time}`;
}

type Block = { kind: "heading" | "item" | "text"; depth: number; text: string };

/** The note's Markdown as plain lines: headings, list items and paragraphs. */
function blocks(body: string, people: Person[]): Block[] {
  const plain = (line: string) =>
    line
      .replace(/@(S\d+|U-[0-9a-f]{4})/g, (_match, handle: string) => {
        return people.find((p) => p.handle === handle)?.name ?? "someone";
      })
      .replace(/!\[[^\]]*\]\([^)]*\)/g, "")
      .replace(/\[([^\]]*)\]\([^)]*\)/g, "$1")
      .replace(/(\*\*|__|\*|_|`|~~)(.+?)\1/g, "$2")
      .trim();
  const result: Block[] = [];
  for (const line of body.split("\n")) {
    const heading = /^#{1,6}\s+(.*)$/.exec(line);
    const item = /^(\s*)(?:[-*+]|\d+[.)])\s+(?:\[[ xX]\]\s+)?(.*)$/.exec(line);
    if (heading) {
      result.push({ kind: "heading", depth: 0, text: plain(heading[1]!) });
    } else if (item) {
      const depth = Math.min(Math.floor(item[1]!.length / 2), 3);
      result.push({ kind: "item", depth, text: plain(item[2]!) });
    } else if (line.trim() && !/^(-{3,}|\*{3,}|>)\s*$/.test(line.trim())) {
      result.push({ kind: "text", depth: 0, text: plain(line) });
    }
  }
  return result.filter((b) => b.text).slice(0, 8);
}

/** Someone's profile picture, or null to draw their initial instead. */
async function picture(url: string | null) {
  if (!url) return null;
  try {
    const response = await fetch(url, { signal: AbortSignal.timeout(2500) });
    if (!response.ok) return null;
    const type = response.headers.get("content-type") ?? "image/png";
    const data = Buffer.from(await response.arrayBuffer()).toString("base64");
    return `data:${type};base64,${data}`;
  } catch {
    return null;
  }
}

const read = (file: string) =>
  readFile(join(process.cwd(), "src/assets", file));

export default async function Image({
  params,
}: {
  params: Promise<{ token: string }>;
}) {
  const { token } = await params;
  const [preview, inter, interSemiBold, newsreader, logo] = await Promise.all([
    linkPreview(token),
    read("fonts/Inter-Regular.ttf"),
    read("fonts/Inter-SemiBold.ttf"),
    read("fonts/Newsreader-Regular.ttf"),
    readFile(join(process.cwd(), "public/hobola.svg")),
  ]);

  // Same people and order as the note page: speakers, then the owner.
  const people = (preview?.people ?? [])
    .filter((p) => p.isOwner || p.handle.startsWith("S"))
    .sort((a, b) => Number(a.isOwner) - Number(b.isOwner));
  const faces = await Promise.all(
    people.slice(0, 4).map(async (person) => ({
      person,
      src: person.memberId ? await picture(person.memberImage) : null,
    })),
  );
  const isPublic = preview?.access === "public";
  // Long titles step down a size so more of them fits in two lines.
  const long = (preview?.title.length ?? 0) > 50;
  const titleSize = isPublic ? (long ? 50 : 60) : long ? 58 : 68;
  const lines = preview?.body ? blocks(preview.body, preview.people) : [];

  return new ImageResponse(
    <div
      style={{
        width: "100%",
        height: "100%",
        display: "flex",
        flexDirection: "column",
        background: color.bg,
        color: color.text,
        fontFamily: "Inter",
        padding: isPublic ? "72px 96px 0" : "72px 96px 80px",
      }}
    >
      <img
        src={`data:image/svg+xml;base64,${logo.toString("base64")}`}
        width={44}
        height={44}
        style={{ flexShrink: 0 }}
        alt=""
      />

      {/* Private cards sit the title at the bottom, public ones lead into the note. */}
      <div
        style={{
          display: "flex",
          flexDirection: "column",
          flexShrink: 0,
          marginTop: isPublic ? 48 : "auto",
        }}
      >
        {preview && !isPublic && (
          <div
            style={{
              display: "flex",
              alignItems: "center",
              gap: 10,
              marginBottom: 20,
              fontSize: 22,
              color: color.text2,
            }}
          >
            <svg
              width="22"
              height="22"
              viewBox="0 0 24 24"
              fill="none"
              stroke={color.text2}
              strokeWidth="2"
              strokeLinecap="round"
              strokeLinejoin="round"
            >
              <rect width="18" height="11" x="3" y="11" rx="2" ry="2" />
              <path d="M7 11V7a5 5 0 0 1 10 0v4" />
            </svg>
            Private note
          </div>
        )}
        <div
          style={{
            display: "block",
            fontFamily: "Newsreader",
            fontSize: titleSize,
            lineHeight: 1.1,
            letterSpacing: "-0.02em",
            lineClamp: isPublic ? 2 : 3,
          }}
        >
          {preview?.title ?? "This link no longer works"}
        </div>
        {preview && (
          <div
            style={{
              display: "flex",
              alignItems: "center",
              gap: 16,
              marginTop: 28,
              fontSize: 22,
              color: color.text2,
            }}
          >
            <div style={{ display: "flex" }}>
              {faces.map(({ person, src }, index) => {
                const hue = person.isOwner
                  ? color.text3
                  : personHue(person.memberId ?? person.handle);
                return (
                  <div
                    key={person.handle}
                    style={{
                      display: "flex",
                      padding: 3,
                      marginLeft: index === 0 ? -3 : -9,
                      borderRadius: 999,
                      background: color.bg,
                    }}
                  >
                    {src ? (
                      <img
                        src={src}
                        width={32}
                        height={32}
                        style={{ borderRadius: 16 }}
                        alt=""
                      />
                    ) : (
                      <div
                        style={{
                          display: "flex",
                          width: 32,
                          height: 32,
                          borderRadius: 16,
                          alignItems: "center",
                          justifyContent: "center",
                          fontSize: 15,
                          fontWeight: 600,
                          background: person.memberId ? hue : color.bg,
                          color: person.memberId ? "#ffffff" : hue,
                          border: person.memberId
                            ? "none"
                            : `1.5px solid ${hue}`,
                        }}
                      >
                        {initial(person.name)}
                      </div>
                    )}
                  </div>
                );
              })}
            </div>
            {`${when(preview.startedAt)}  ·  ${duration(preview.durationSeconds)}`}
          </div>
        )}
      </div>

      {isPublic && (
        <div
          style={{
            display: "flex",
            position: "relative",
            flexDirection: "column",
            flexGrow: 1,
            flexBasis: 0,
            marginTop: 52,
            overflow: "hidden",
            fontSize: 24,
            lineHeight: 1.5,
            color: color.text2,
          }}
        >
          {lines.map((block, index) => (
            <div
              key={index}
              style={{
                display: "flex",
                flexShrink: 0,
                marginTop: block.kind === "heading" && index > 0 ? 20 : 0,
                marginBottom: block.kind === "heading" ? 6 : 4,
                paddingLeft: block.kind === "item" ? block.depth * 30 : 0,
                fontWeight: block.kind === "heading" ? 600 : 400,
                color: block.kind === "heading" ? color.text : color.text2,
              }}
            >
              {block.kind === "item" && (
                <div
                  style={{
                    display: "flex",
                    width: 26,
                    flexShrink: 0,
                    color: color.text3,
                  }}
                >
                  •
                </div>
              )}
              <div style={{ display: "block", lineClamp: 1 }}>{block.text}</div>
            </div>
          ))}
          <div
            style={{
              position: "absolute",
              left: 0,
              right: 0,
              bottom: 0,
              height: 150,
              backgroundImage: `linear-gradient(to bottom, rgba(30, 30, 30, 0), ${color.bg})`,
            }}
          />
        </div>
      )}
    </div>,
    {
      ...size,
      fonts: [
        { name: "Inter", data: inter, weight: 400 },
        { name: "Inter", data: interSemiBold, weight: 600 },
        { name: "Newsreader", data: newsreader, weight: 400 },
      ],
    },
  );
}
