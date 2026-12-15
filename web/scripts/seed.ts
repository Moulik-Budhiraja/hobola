// Local testing only: what `dev-seed.ts` and the tests fill an empty,
// migrated database with. Four people, two spaces, folders (some restricted)
// and notes, with a device token and a browser session for each person.
import { type Client } from "@libsql/client";
import { createHash, randomBytes } from "node:crypto";

const hash = (t: string) => createHash("sha256").update(t).digest("hex");
const seconds = (date: Date) => Math.floor(date.getTime() / 1000);

type Said = [speaker: string | null, text: string, aside?: boolean];

/** A conversation whose lines start a few seconds apart. */
function conversation(start: Date, lines: Said[]) {
  let at = start.getTime();
  const out = lines.map(([speaker, text, aside]) => {
    const line = {
      speaker,
      start: new Date(at).toISOString(),
      text,
      aside: aside ?? false,
    };
    at += 4000 + text.length * 60;
    return line;
  });
  return {
    start: start.toISOString(),
    end: new Date(at).toISOString(),
    lines: out,
  };
}

/** A time of day some days ago, in this machine's timezone. */
function daysAgo(days: number, hour: number, minute = 0) {
  const date = new Date();
  date.setDate(date.getDate() - days);
  date.setHours(hour, minute, 0, 0);
  return date;
}

export const samplePeople = [
  ["ana", "Ana Reyes"],
  ["ben", "Ben Okafor"],
  ["cara", "Cara Lind"],
  ["dan", "Dan Wu"],
] as const;

export type Seeded = {
  users: Record<
    (typeof samplePeople)[number][0],
    {
      id: string;
      name: string;
      token: string;
      phoneToken: string;
      session: string;
    }
  >;
  spaces: { product: string; board: string };
  folders: Record<
    "roadmap" | "q3" | "launch" | "finance" | "hiring" | "offers" | "archive",
    string
  >;
  notes: Record<string, string>;
};

export async function seed(
  client: Client,
  domain = "example.org",
): Promise<Seeded> {
  const run = (sql: string, args: (string | number | null)[]) =>
    client.execute({ sql, args });
  const now = seconds(new Date());

  // People, each with a Mac's token, an iPhone's token and a browser session.
  const users = {} as Seeded["users"];
  for (const [key, name] of samplePeople) {
    const id = `seed-${key}`;
    const token = randomBytes(36).toString("base64url");
    const session = randomBytes(24).toString("base64url");
    await run("INSERT INTO hobola_user (id, name, email) VALUES (?, ?, ?)", [
      id,
      name,
      `${key}@${domain}`,
    ]);
    await run(
      "INSERT INTO hobola_device (id, userId, name, kind, home, tokenHash, createdAt) VALUES (?, ?, ?, 'mac', 1, ?, ?)",
      [
        crypto.randomUUID(),
        id,
        `${name.split(" ")[0]}'s Mac`,
        hash(token),
        now,
      ],
    );
    await run(
      "INSERT INTO hobola_session (sessionToken, userId, expires) VALUES (?, ?, ?)",
      [session, id, now + 30 * 86_400],
    );
    const phoneToken = randomBytes(36).toString("base64url");
    await run(
      "INSERT INTO hobola_device (id, userId, name, kind, home, tokenHash, createdAt) VALUES (?, ?, ?, 'phone', 0, ?, ?)",
      [
        crypto.randomUUID(),
        id,
        `${name.split(" ")[0]}'s iPhone`,
        hash(phoneToken),
        now,
      ],
    );
    users[key] = { id, name, token, phoneToken, session };
  }

  // Spaces. Ana, Ben and Cara are in Product. Only Ben and Cara are in Board.
  const spaces = { product: "seed-product", board: "seed-board" };
  for (const [id, name, owner, members] of [
    [spaces.product, "Product", "ana", ["ben", "cara"]],
    [spaces.board, "Board", "cara", ["ben"]],
  ] as const) {
    await run(
      "INSERT INTO hobola_space (id, name, createdById, createdAt) VALUES (?, ?, ?, ?)",
      [id, name, users[owner].id, now],
    );
    for (const key of [owner, ...members]) {
      await run(
        "INSERT INTO hobola_space_member (spaceId, userId, role, createdAt) VALUES (?, ?, ?, ?)",
        [id, users[key].id, key === owner ? "owner" : "member", now],
      );
    }
  }
  await run(
    "INSERT INTO hobola_space_invite (spaceId, email, invitedById, createdAt) VALUES (?, ?, ?, ?)",
    [spaces.product, `erin@${domain}`, users.ana.id, now],
  );

  // Folders in Product. Finance is restricted to Ana and Ben. Hiring is
  // restricted to Ben and Cara, which hides Offers inside it from Ana too.
  const folders = {
    roadmap: "seed-roadmap",
    q3: "seed-q3",
    launch: "seed-launch",
    finance: "seed-finance",
    hiring: "seed-hiring",
    offers: "seed-offers",
    archive: "seed-archive",
  };
  for (const [id, name, parent, restrictedTo] of [
    [folders.roadmap, "Roadmap", null, null],
    [folders.q3, "Q3", folders.roadmap, null],
    [folders.launch, "Launch", folders.q3, null],
    [folders.finance, "Finance", null, ["ana", "ben"]],
    [folders.hiring, "Hiring", null, ["ben", "cara"]],
    [folders.offers, "Offers", folders.hiring, null],
    [folders.archive, "Archive", null, null],
  ] as const) {
    await run(
      "INSERT INTO hobola_folder (id, spaceId, parentId, name, restricted, createdAt) VALUES (?, ?, ?, ?, ?, ?)",
      [id, spaces.product, parent, name, restrictedTo ? 1 : 0, now],
    );
    for (const key of restrictedTo ?? []) {
      await run(
        "INSERT INTO hobola_folder_member (folderId, userId) VALUES (?, ?)",
        [id, users[key].id],
      );
    }
  }

  // Notes. Each one's first person is its owner.
  const notes: Seeded["notes"] = {};
  const note = async (input: {
    key: string;
    owner: keyof Seeded["users"];
    space?: string;
    folder?: string;
    title: string;
    body: string;
    start: Date;
    /** Everyone but the owner: what the owner calls them, and their account if linked. */
    others?: [label: string, member?: keyof Seeded["users"]][];
    transcript: ReturnType<typeof conversation>[];
  }) => {
    const id = `seed-note-${input.key}`;
    const end = new Date(input.transcript.at(-1)?.end ?? input.start);
    const duration = input.transcript.reduce(
      (sum, c) =>
        sum + (new Date(c.end).getTime() - new Date(c.start).getTime()) / 1000,
      0,
    );
    await run(
      "INSERT INTO hobola_note (id, ownerId, sourceKey, spaceId, folderId, title, body, transcript, startedAt, endedAt, durationSeconds, publishedAt, updatedAt) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
      [
        id,
        users[input.owner].id,
        `seed:${input.key}`,
        input.space ?? null,
        input.folder ?? null,
        input.title,
        input.body,
        JSON.stringify(input.transcript),
        seconds(input.start),
        seconds(end),
        Math.round(duration),
        now,
        now,
      ],
    );
    const people: [string, string, number, string | null][] = [
      ["S1", users[input.owner].name.split(" ")[0]!, 1, users[input.owner].id],
      ...(input.others ?? []).map(
        ([label, member], index): [string, string, number, string | null] => [
          `S${index + 2}`,
          label,
          0,
          member ? users[member].id : null,
        ],
      ),
    ];
    for (const [handle, label, isOwner, memberId] of people) {
      await run(
        "INSERT INTO hobola_note_person (noteId, handle, label, isOwner, memberId, linkedBy, linkedAt) VALUES (?, ?, ?, ?, ?, ?, ?)",
        [
          id,
          handle,
          label,
          isOwner,
          memberId,
          memberId ? "owner" : null,
          memberId ? now : null,
        ],
      );
    }
    notes[input.key] = id;
    return id;
  };

  // Ana's own, only in her My notes.
  await note({
    key: "ana-private",
    owner: "ana",
    title: "Dentist and taxes",
    start: daysAgo(0, 8, 40),
    body: "## To do\n\n- Book the dentist for the periwinkle crown\n- Send the accountant last year's receipts\n\n@S2 offered to drive on Thursday.",
    others: [["Marco"]],
    transcript: [
      conversation(daysAgo(0, 8, 40), [
        ["S1", "I still need to book the dentist about the periwinkle crown."],
        ["S2", "I can drive you on Thursday if that helps."],
        ["S1", "That would be great, and remind me about the receipts."],
      ]),
    ],
  });

  // Ben's own, which nobody else may find.
  await note({
    key: "ben-private",
    owner: "ben",
    title: "Quokka salary negotiation",
    start: daysAgo(1, 18, 5),
    body: "Notes to self before asking for a raise. The quokka number is the floor.",
    transcript: [
      conversation(daysAgo(1, 18, 5), [
        ["S1", "The quokka number is what I will not go below."],
        [null, "Sounds like a plan."],
      ]),
    ],
  });

  // At the top of Product, where all three can see it.
  await note({
    key: "weekly",
    owner: "ben",
    space: spaces.product,
    title: "Weekly sync",
    start: daysAgo(0, 10, 5),
    body: "## Decisions\n\n- Ship the **launch** checklist by Friday\n- @S2 owns the budget numbers, @S3 reviews them\n\n## Follow-ups\n\n1. Ask legal about the pricing page\n2. Book the launch retro\n\nSee the [checklist](https://example.com/checklist).",
    others: [["Ana", "ana"], ["Cara", "cara"], ["Priya"]],
    transcript: [
      conversation(daysAgo(0, 10, 5), [
        ["S1", "Let's start with the launch checklist."],
        ["S2", "The budget is the open question for me."],
        ["S3", "I can review the budget numbers tomorrow morning."],
        ["S2", "Then the budget review happens before Friday."],
        ["S4", "Does the budget include the launch event?"],
        ["S1", "Yes, the budget covers the event and the retro."],
        ["S2", "Hang on, someone is at the door.", true],
        [null, "Is this the room for the weekly sync?"],
        ["S1", "It is. We are nearly done."],
      ]),
      conversation(daysAgo(0, 10, 40), [
        ["S3", "One more thing about pricing before we go."],
        ["S1", "Ask legal about the pricing page first."],
      ]),
    ],
  });

  // Inside Roadmap / Q3, which all three can see.
  await note({
    key: "q3",
    owner: "ana",
    space: spaces.product,
    folder: folders.q3,
    title: "Q3 planning",
    start: daysAgo(1, 14, 30),
    body: "We agreed on three bets for the quarter.\n\n- Search on the web and the phone\n- Faster sync\n- A launch in September, run as in the [launch day run-through](/notes/seed-note-launch)\n\n@S2 will write up the plan.",
    others: [["Ben", "ben"]],
    transcript: [
      conversation(daysAgo(1, 14, 30), [
        ["S1", "Three bets for the quarter, starting with search."],
        ["S2", "Search should cover what was said, not only the notes."],
        ["S1", "Agreed. I will plan the launch for September."],
      ]),
    ],
  });
  await note({
    key: "launch",
    owner: "cara",
    space: spaces.product,
    folder: folders.launch,
    title: "Launch day run-through",
    start: daysAgo(3, 16, 0),
    body: "A run-through of launch day, hour by hour.",
    others: [["Ana", "ana"]],
    transcript: [
      conversation(daysAgo(3, 16, 0), [
        ["S1", "At nine we publish the post."],
        ["S2", "At ten I check the launch numbers."],
      ]),
    ],
  });

  // In Finance, which only Ana and Ben can see.
  await note({
    key: "finance",
    owner: "ben",
    space: spaces.product,
    folder: folders.finance,
    title: "Capybara budget review",
    start: daysAgo(2, 11, 0),
    body: "The capybara project is over budget by a tenth.\n\n- Cut the event\n- Keep the retro",
    others: [["Ana", "ana"]],
    transcript: [
      conversation(daysAgo(2, 11, 0), [
        ["S1", "The capybara project is over budget."],
        ["S2", "By how much is capybara over?"],
        ["S1", "About a tenth, so we cut the event."],
      ]),
    ],
  });

  // In Hiring and Hiring / Offers, which Ana can't see.
  await note({
    key: "hiring",
    owner: "ben",
    space: spaces.product,
    folder: folders.hiring,
    title: "Axolotl candidate debrief",
    start: daysAgo(2, 15, 0),
    body: "The axolotl candidate was strong on systems and weak on product.",
    others: [["Cara", "cara"]],
    transcript: [
      conversation(daysAgo(2, 15, 0), [
        ["S1", "What did you think of the axolotl candidate?"],
        ["S2", "Strong on systems. I would make an offer."],
      ]),
    ],
  });
  await note({
    key: "offers",
    owner: "cara",
    space: spaces.product,
    folder: folders.offers,
    title: "Narwhal offer terms",
    start: daysAgo(4, 9, 30),
    body: "The narwhal offer goes out on Monday.",
    others: [["Ben", "ben"]],
    transcript: [
      conversation(daysAgo(4, 9, 30), [
        ["S1", "The narwhal offer goes out on Monday."],
        ["S2", "With the budget we agreed."],
      ]),
    ],
  });

  // In Board, a space Ana isn't in.
  await note({
    key: "board",
    owner: "cara",
    space: spaces.board,
    title: "Ocelot board prep",
    start: daysAgo(5, 13, 0),
    body: "Ocelot numbers for the board, and the launch date.",
    others: [["Ben", "ben"]],
    transcript: [
      conversation(daysAgo(5, 13, 0), [
        ["S1", "The ocelot numbers are ready for the board."],
        ["S2", "I will bring the budget slide."],
      ]),
    ],
  });

  // Older notes of Ana's, so the lists have several days and a past year.
  const topics = [
    ["Design review", "We walked through the new sidebar and the drawer."],
    ["Customer call with Northwind", "They want search and a phone layout."],
    ["Onboarding retro", "What went well, and what to change next time."],
    ["Pricing workshop", "Three tiers, and a budget for discounts."],
    ["Sync with support", "The top five questions this month."],
    ["Lunch with Marco", "He is moving to Lisbon in the spring."],
  ] as const;
  for (const [index, [title, summary]] of topics.entries()) {
    const start =
      index === 5
        ? daysAgo(400, 12, 30)
        : daysAgo(6 + index * 3, 9 + index, 15);
    await note({
      key: `older-${index}`,
      owner: "ana",
      space: index % 2 === 0 ? spaces.product : undefined,
      folder: index === 2 ? folders.roadmap : undefined,
      title,
      start,
      body: `${summary}\n\n- First point\n- Second point\n\n@S2 took notes too.`,
      others: [["Ben", "ben"]],
      transcript: [
        conversation(start, [
          ["S1", summary],
          ["S2", "I wrote that down."],
          ["S1", "Good. Anything else before we stop?"],
          ["S2", "Nothing from me."],
        ]),
      ],
    });
  }

  // A long one, for scrolling and for a long transcript beside the note.
  const longStart = daysAgo(1, 9, 0);
  await note({
    key: "long",
    owner: "ana",
    space: spaces.product,
    folder: folders.roadmap,
    title:
      "Roadmap offsite, the whole morning in one long note with a long title",
    start: longStart,
    body: Array.from(
      { length: 12 },
      (_, i) =>
        `## Session ${i + 1}\n\nWe talked through item ${i + 1} of the roadmap, what it costs and who owns it. @S2 argued for doing less, and @S3 for doing it sooner.\n\n- Owner: @S${(i % 3) + 1}\n- Cost: ${i + 2} weeks\n`,
    ).join("\n"),
    others: [
      ["Ben", "ben"],
      ["Cara", "cara"],
    ],
    transcript: Array.from({ length: 4 }, (_, c) =>
      conversation(
        new Date(longStart.getTime() + c * 45 * 60_000),
        Array.from({ length: 30 }, (_, i): Said => [
          `S${(i % 3) + 1}`,
          `Point ${i + 1} of session ${c + 1}: the roadmap item, its cost in weeks, and whether the launch moves because of it.`,
          i % 11 === 10,
        ]),
      ),
    ),
  });

  return { users, spaces, folders, notes };
}
